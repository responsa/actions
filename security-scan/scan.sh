#!/usr/bin/env bash
# Report-only security scan: never exits non-zero because of findings.
# Secrets found in the image are reported as rule + path only: values are stripped from the JSON too.
set -uo pipefail

TRIVY_IMAGE="ghcr.io/aquasecurity/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36"
ZIZMOR_IMAGE="ghcr.io/zizmorcore/zizmor:1.33.1@sha256:ecd3ffe6158de1322e05a044ed43749bee12b1dccb7e1a7859bc6ac4b2a1c516"
DB_REPOS="mirror.gcr.io/aquasec/trivy-db:2,ghcr.io/aquasecurity/trivy-db:2,public.ecr.aws/aquasecurity/trivy-db:2"
JAVA_DB_REPOS="mirror.gcr.io/aquasec/trivy-java-db:1,ghcr.io/aquasecurity/trivy-java-db:1,public.ecr.aws/aquasecurity/trivy-java-db:1"

DOCKER="${DOCKER:-docker}"
WORKSPACE="${GITHUB_WORKSPACE:-$PWD}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
PLATFORM="${PLATFORMS%%,*}"
CACHE_DIR="${RUNNER_TEMP:-/tmp}/trivy-cache"
mkdir -p "$OUT_DIR" "$CACHE_DIR"

say() { echo "$*" >> "$SUMMARY"; }
C='def c: tostring | gsub("\\|"; "\\|");'  # jq helper: escape pipes inside markdown table cells

say "## 🔒 Security scan (report only, never blocks the build)"
say ""

# ---- 1. Image: vulnerabilities and secrets -------------------------------------------------
REF="" SRC="" MOUNTS=()
FIRST_TAG="${IMAGE_TAGS%%,*}"
if [ "$IMAGE_PUSHED" = "true" ]; then
  # pushed: by digest when the build reports one, otherwise by the first tag (builds pushed by buildx --push)
  if [ -n "$IMAGE_DIGEST" ] && [ -n "$IMAGE_NAME" ]; then
    REF="$IMAGE_NAME@$IMAGE_DIGEST"
  else
    REF="$FIRST_TAG"
  fi
  SRC="remote"
  DOCKER_CFG="${DOCKER_CONFIG:-$HOME/.docker}"
  # registry credentials of docker/login-action, read-only; Trivy picks them per registry host
  [ -f "$DOCKER_CFG/config.json" ] && MOUNTS=(-v "$DOCKER_CFG:/docker-config:ro" -e DOCKER_CONFIG=/docker-config)
elif [ -n "$FIRST_TAG" ]; then
  if "$DOCKER" image inspect "$FIRST_TAG" > /dev/null 2>&1; then
    REF="$FIRST_TAG" SRC="docker"
    MOUNTS=(-v /var/run/docker.sock:/var/run/docker.sock)
  fi
fi

say "### Image"
if [ -z "$REF" ]; then
  say "Not scanned: image neither pushed nor loaded in the local daemon."
else
  say "\`$REF\` ($PLATFORM)"
  say ""
  "$DOCKER" run --rm ${MOUNTS[@]+"${MOUNTS[@]}"} -v "$CACHE_DIR:/root/.cache/trivy" -v "$OUT_DIR:/out" "$TRIVY_IMAGE" \
    image --quiet --timeout 8m --scanners vuln,secret --image-src "$SRC" --platform "$PLATFORM" \
    --db-repository "$DB_REPOS" --java-db-repository "$JAVA_DB_REPOS" \
    --format json --output /out/trivy-image.json "$REF"
  rc=$?
  if [ $rc -ne 0 ] || [ ! -s "$OUT_DIR/trivy-image.json" ]; then
    say "⚠️ Trivy image scan failed (exit $rc): see the step log."
  else
    # drop matched text and code lines of secret findings before the JSON leaves the runner
    jq 'del(.Results[]?.Secrets[]?.Match, .Results[]?.Secrets[]?.Code)' "$OUT_DIR/trivy-image.json" > "$OUT_DIR/x.json" \
      && mv "$OUT_DIR/x.json" "$OUT_DIR/trivy-image.json"
    say "| Severity | Vulnerabilities | With a fix |"
    say "|-|-|-|"
    jq -r '[.Results[]?.Vulnerabilities[]?] as $v
      | ("CRITICAL","HIGH","MEDIUM","LOW","UNKNOWN") as $s
      | ($v | map(select(.Severity == $s))) as $x
      | "| \($s) | \($x | length) | \($x | map(select((.FixedVersion // "") != "")) | length) |"' \
      "$OUT_DIR/trivy-image.json" >> "$SUMMARY"
    FIXABLE=$(jq -r "$C"'[.Results[]?.Vulnerabilities[]?
        | select((.Severity == "CRITICAL" or .Severity == "HIGH") and (.FixedVersion // "") != "")]
      | unique_by([.VulnerabilityID, .PkgName]) | sort_by(.Severity != "CRITICAL") | .[:30][]
      | "| \(.Severity) | \(.VulnerabilityID|c) | \(.PkgName|c) | \(.InstalledVersion|c) | \(.FixedVersion|c) |"' \
      "$OUT_DIR/trivy-image.json")
    if [ -n "$FIXABLE" ]; then
      say ""
      say "Critical and high with a fix (first 30):"
      say ""
      say "| Severity | ID | Package | Installed | Fixed |"
      say "|-|-|-|-|-|"
      say "$FIXABLE"
    fi
    SECRETS=$(jq -r "$C"'.Results[]? | .Target as $t | .Secrets[]?
      | "| \(.Severity) | \(.RuleID|c) | \($t|c):\(.StartLine) |"' "$OUT_DIR/trivy-image.json")
    say ""
    if [ -n "$SECRETS" ]; then
      say "Secrets in the image layers (rule and path only):"
      say ""
      say "| Severity | Rule | Path |"
      say "|-|-|-|"
      say "$SECRETS"
    else
      say "No secrets found in the image layers."
    fi
  fi
fi
say ""

# ---- 2. Dockerfile misconfigurations -------------------------------------------------------
say "### Dockerfile"
DF_PATH="${CONTEXT_DIR%/}/$DOCKERFILE"
if [ ! -f "$WORKSPACE/$DF_PATH" ]; then
  say "Not scanned: \`$DF_PATH\` not found."
else
  "$DOCKER" run --rm -v "$WORKSPACE:/src:ro" -v "$CACHE_DIR:/root/.cache/trivy" -v "$OUT_DIR:/out" "$TRIVY_IMAGE" \
    config --quiet --misconfig-scanners dockerfile --file-patterns "dockerfile:$(basename "$DOCKERFILE")" \
    --format json --output /out/trivy-config.json "/src/$DF_PATH"
  rc=$?
  if [ $rc -ne 0 ] || [ ! -s "$OUT_DIR/trivy-config.json" ]; then
    say "⚠️ Trivy config scan failed (exit $rc): see the step log."
  else
    ROWS=$(jq -r "$C"'.Results[]? | .Misconfigurations[]? | select(.Status == "FAIL")
      | "| \(.Severity) | \(.ID|c) | \(.Title|c) |"' "$OUT_DIR/trivy-config.json")
    if [ -n "$ROWS" ]; then
      say "\`$DF_PATH\`"
      say ""
      say "| Severity | Check | Title |"
      say "|-|-|-|"
      say "$ROWS"
    else
      say "\`$DF_PATH\`: no findings."
    fi
  fi
fi
say ""

# ---- 3. GitHub workflows of the caller (zizmor) --------------------------------------------
say "### Workflows (zizmor)"
"$DOCKER" run --rm -e GH_TOKEN -v "$WORKSPACE:/src:ro" "$ZIZMOR_IMAGE" \
  --format json --persona regular /src > "$OUT_DIR/zizmor.json" 2> "$OUT_DIR/zizmor.log"
rc=$?
# 0 = no findings, 10-14 = findings by highest severity; anything else is a tool error
if { [ $rc -ne 0 ] && [ $rc -lt 10 ]; } || ! jq -e 'type == "array"' "$OUT_DIR/zizmor.json" > /dev/null 2>&1; then
  say "⚠️ zizmor failed (exit $rc): see zizmor.log in the artifact."
else
  ROWS=$(jq -r "$C"'group_by([.ident, .determinations.severity])
    | map({i: .[0].ident, s: .[0].determinations.severity, n: length})
    | sort_by(.s as $s | (["High","Medium","Low","Informational","Unknown"] | index($s)) // 9, -.n)[]
    | "| \(.s|c) | \(.i|c) | \(.n) |"' "$OUT_DIR/zizmor.json")
  if [ -n "$ROWS" ]; then
    say "| Severity | Audit | Findings |"
    say "|-|-|-|"
    say "$ROWS"
    say ""
    say "Details: \`zizmor.json\` in the artifact, or run \`zizmor .\` locally."
  else
    say "No findings."
  fi
fi
exit 0
