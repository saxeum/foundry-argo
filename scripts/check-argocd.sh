#!/usr/bin/env bash
#
# Static validation of this tree: the registry, the projects and the
# ApplicationSet agree with each other, and the properties that keep a deploy
# boring are present. It is not a sync.
#
# The charts themselves are validated in foundry (`scripts/chart-test.sh`); the
# overlay render happens there too, because the charts live there.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "FAIL: $*" >&2; exit 1; }

command -v yq >/dev/null || fail "yq is required"
command -v python3 >/dev/null || fail "python3 is required"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

appset=clusters/staging/appset.yaml

while IFS= read -r f; do yq eval '.' "$f" >/dev/null || fail "parse $f"; done < <(find . -name '*.yaml' -not -path './.git*' | sort)

[ "$(yq -r '.spec.generators[0].git.files[0].path' "$appset")" = "apps/*.yaml" ] \
  || fail "the generator does not read the registry"
[ "$(yq -r '.spec.generators[0].git.repoURL' "$appset")" = "https://github.com/saxeum/foundry-argo.git" ] \
  || fail "the generator reads another repository"
[ "$(yq -r '.spec.generators[0].git.revision' "$appset")" = "main" ] \
  || fail "the generator does not read main"
[ "$(yq -r '.spec.goTemplate' "$appset")" = "true" ] || fail "goTemplate is off"
yq -e '.spec.goTemplateOptions | contains(["missingkey=error"])' "$appset" >/dev/null \
  || fail "a missing registry key is not an error"

[ "$(yq -r '.spec.template.spec.syncPolicy.automated.prune' "$appset")" = "false" ] \
  || fail "the appset prunes workloads"
[ "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "$appset")" = "0" ] \
  || fail "the appset has no sync wave"
[ "$(yq -r '.spec.template.spec.syncPolicy.syncOptions // [] | .[]' "$appset" | grep -c 'CreateNamespace=true' || true)" = "0" ] \
  || fail "the appset asks Argo to create a Namespace, which the app project forbids"

# The template's sources, in the order the templatePatch restates them.
#
# There is no source for the app repository. Everything an Application renders
# lives here: the chart tag and the digests in the registry, the envelope and
# profiles, and values/<app>-<component>.yaml. The app repository is read
# to be built, never to be deployed, so a deploy cannot need a commit there and
# Argo never reads one repository at two revisions.
sources=$(yq -r '.spec.template.spec.sources | length' "$appset")
[ "$sources" = "3" ] || fail "the template has $sources sources, want 3"
yq -e '.spec.template.spec.sources[] | select(.path == "charts/app-api")' "$appset" >/dev/null \
  || fail "no api chart source"
yq -e '.spec.template.spec.sources[] | select(.path == "charts/app-web")' "$appset" >/dev/null \
  || fail "no web chart source"
if yq -e '.spec.template.spec.sources[] | select(.ref == "app")' "$appset" >/dev/null 2>&1; then
  fail "the appset still reads the app repository"
fi
yq -e '.spec.template.spec.sources[] | select(.ref == "argo") | .repoURL == "https://github.com/saxeum/foundry-argo.git"' "$appset" >/dev/null \
  || fail "the argo ref is not this repository"
yq -e '.spec.template.spec.sources[] | select(.ref == "argo") | .targetRevision == "main"' "$appset" >/dev/null \
  || fail "the argo ref is not main"

# Values: this repository supplies the app's own values, the profile and the
# envelope; the digest is a parameter from the registry, not a values file, so
# it cannot be set in two places.
for vf in '$argo/values/{{ .name }}-api.yaml' '$argo/profiles/{{ .tier }}/values.yaml' '$argo/environments/{{ .env }}/values.yaml'; do
  yq -e ".spec.template.spec.sources[].helm.valueFiles[]? | select(. == \"$vf\")" "$appset" >/dev/null \
    || fail "appset is missing valueFile $vf"
done
yq -e '.spec.template.spec.sources[] | select(.path == "charts/app-api") | .helm.parameters[] | select(.name == "image.digest") | .value == "{{ .digest.api }}"' "$appset" >/dev/null \
  || fail "the api chart does not render the resolved digest"
yq -e '.spec.template.spec.sources[] | select(.path == "charts/app-web") | .helm.parameters[] | select(.name == "image.digest") | .value == "{{ .digest.web }}"' "$appset" >/dev/null \
  || fail "the web chart does not render the resolved digest"
if yq -e '.spec.template.spec.sources[].helm.valueFiles[]? | select(test("values-(dev|staging)"))' "$appset" >/dev/null 2>&1; then
  fail "appset still reads an app env values file; the digest would have two homes"
fi

# The app registry is read by a git files generator with the glob apps/*.yaml,
# and that glob matches files under subdirectories too. So every yaml under apps/
# is fed to the template: one file without name/env there breaks generation for
# every app, and the Applications that already exist are then never updated.
# Keep values in values/, and keep this check as the thing that notices.
while IFS= read -r f; do
  for key in name env; do
    [ "$(yq -r ".$key // \"missing\"" "$f")" != "missing" ] \
      || fail "$f is under apps/ but has no $key: the generator glob will read it and fail"
  done
done < <(find apps -name '*.yaml' -type f | sort)

# Every valueFile a source reads must exist, with the registry's values
# substituted into the template. A path that renders to nothing does not fail
# here, or in CI: it fails in the cluster, later, as ComparisonError on an
# Application nobody is watching.
for f in apps/*.yaml; do
  name=$(yq -r '.name' "$f"); env=$(yq -r '.env' "$f"); tier=$(yq -r '.tier' "$f")
  while IFS= read -r vf; do
    case "$vf" in
      \$argo/*) ;;
      *) continue ;;
    esac
    p=$(printf '%s' "${vf#\$argo/}" | sed -e "s|{{[[:space:]]*\.name[[:space:]]*}}|$name|g" \
                                        -e "s|{{[[:space:]]*\.env[[:space:]]*}}|$env|g" \
                                        -e "s|{{[[:space:]]*\.tier[[:space:]]*}}|$tier|g")
    [ -f "$p" ] || fail "valueFile '$vf' renders to '$p', which does not exist (app $name-$env)"
  done < <(yq -r '.spec.template.spec.sources[].helm.valueFiles[]?' "$appset" | sort -u)
done


# Every source an addon Application reads must be permitted by the project that
# Application names. This is the same InvalidSpecError class the app projects can
# hit, and it is silent in a different way: the Application simply never compares.
for f in clusters/staging/addons/*.yaml; do
  # Not every file here is an Application: storageclass.yaml is the object itself.
  [ "$(yq -r '.kind' "$f")" = "Application" ] || continue
  project=$(yq -r '.spec.project' "$f")
  proj_file="clusters/staging/projects/$project.yaml"
  [ -f "$proj_file" ] || fail "$f names project '$project', which has no AppProject"
  permitted=$(yq -r '.spec.sourceRepos[]' "$proj_file")
  while read -r repo; do
    [ -n "$repo" ] || continue
    printf '%s\n' "$permitted" | grep -qxF "$repo" \
      || fail "$f reads $repo, which project '$project' does not permit"
  done < <(yq -r '.spec.sources[].repoURL' "$f" | grep -v '{{')
done

# A valueFile an addon reads must exist here too. The monitoring Application
# pointed at foundry for a file that has lived in this repository since the Argo
# tree moved, which rendered as "no such file or directory" and left the
# Application permanently ComparisonError.
while IFS= read -r path; do
  [ -f "${path#\$values/}" ] || fail "addon valueFile '$path' does not exist in this repository"
done < <(grep -rhoE '\$values/[^[:space:]]+' clusters/ | sort -u)

# Any source with a ref must read THIS repository: a ref pointing at foundry for
# a file that lives here is a ComparisonError, not a sync failure, so it sits
# there looking like Argo being slow.
for f in clusters/staging/addons/*.yaml; do
  grep -qE '^[[:space:]]+ref: ' "$f" || continue
  # Presence in the file must mean presence in the parse: a yq path typo here
  # once made this whole check read nothing and pass on a broken Application.
  [ -n "$(yq -r '.spec.sources[] | select(.ref != null) | .ref' "$f")" ] \
    || fail "$f has a ref this check cannot see: fix the path in this script"
done
refs=$( { yq -r '.spec.template.spec.sources[] | select(.ref != null) | "\(.ref) \(.repoURL)"' "$appset"
         for f in clusters/staging/addons/*.yaml; do
           yq -r '.spec.sources[] | select(.ref != null) | "\(.ref) \(.repoURL)"' "$f"
         done; } | grep . || true)
while read -r ref repo; do
  [ -n "$ref" ] || continue
  case "$repo" in
    "https://github.com/saxeum/foundry-argo.git") ;;
    *) fail "ref '$ref' reads $repo; a values ref must read this repository" ;;
  esac
done <<< "$refs"

# templatePatch restates the sources for an API-only app; it must agree with the
# template's first two or the two drift.
yq -r '.spec.templatePatch' "$appset" > "$tmp/patch.yaml"
python3 - "$tmp/patch.yaml" "$tmp/patch-api.yaml" <<'PY'
import sys
src = open(sys.argv[1]).read().splitlines(keepends=True)
out, keep = [], []
for line in src:
    a = line.strip()
    if a == "{{- if not .web }}": keep.append(True); continue
    if a == "{{- end }}": keep.pop(); continue
    if all(keep): out.append(line)
open(sys.argv[2], "w").write("".join(out))
PY
[ "$(yq -r '.spec.sources | length' "$tmp/patch-api.yaml")" = "2" ] \
  || fail "the api-only patch does not restate two sources"
diff <(yq -o=json '.spec.template.spec.sources | .[0:2]' "$appset") <(yq -o=json '.spec.sources' "$tmp/patch-api.yaml") >/dev/null \
  || fail "templatePatch sources differ from the template's first two"

# A host may be served by one environment only. Two entries whose envelopes both
# enable ingress put two Ingresses on one ALB host (the group is shared), and
# which rule wins is decided by group order rather than by anything visible in
# either file. Before dev had its own name, dev and staging both declared
# app1.foonix.net and only dev's ingress being off kept them apart.
declare -A host_owner
while IFS= read -r f; do
  env=$(yq -r '.env' "$f")
  enabled=$(yq -r '.ingress.enabled // false' "environments/$env/values.yaml")
  [ "$enabled" = "true" ] || continue
  host=$(yq -r '.host' "$f")
  [ -n "$host" ] || fail "$f has no host but its environment enables ingress"
  [ -z "${host_owner[$host]:-}" ] || fail "host $host is claimed by both ${host_owner[$host]} and $f"
  host_owner[$host]="$f"
done < <(find apps -name '*.yaml' -type f | sort)

# The registry: one file per app and environment. No repository or revision:
# nothing reads the app repository any more, so a field naming it would be a
# claim with no reader.
for f in apps/*.yaml; do
  for key in name env namespace tier chartVersion host web database owners image; do
    [ "$(yq -r ".$key // \"missing\"" "$f")" != "missing" ] || fail "$f has no $key"
  done
  [ -f "clusters/staging/projects/$(yq -r '.name' "$f").yaml" ] \
    || fail "$f has no AppProject under clusters/staging/projects"
  # The registry declares a commit; the digest is resolved from it by
  # scripts/resolve-digests.sh. A pasted digest or a short sha in image.* means
  # somebody skipped the resolver, and the two fields would drift apart.
  for component in api web; do
    c=$(yq -r ".image.$component // \"\"" "$f")
    printf '%s' "$c" | grep -qE '^[0-9a-f]{40}$' \
      || fail "$f image.$component is '$c': want a commit sha, resolved by scripts/resolve-digests.sh"
    d=$(yq -r ".digest.$component // \"\"" "$f")
    printf '%s' "$d" | grep -qE '^sha256:[0-9a-f]{64}$' \
      || fail "$f digest.$component is '$d': run scripts/resolve-digests.sh and commit the result"
  done
done

# No two registry files may claim the same Application.
dup=$(for f in apps/*.yaml; do printf '%s-%s\n' "$(yq -r '.name' "$f")" "$(yq -r '.env' "$f")"; done | sort | uniq -d)
[ -z "$dup" ] || fail "duplicate Application in the registry: $dup"

# The envelope and the profiles carry the keys the charts read.
for f in environments/*/values.yaml; do
  [ -n "$(yq -r '.environment // ""' "$f")" ] || fail "$f has no environment"
done
for f in profiles/*/values.yaml; do
  [ -n "$(yq -r '.tier // ""' "$f")" ] || fail "$f has no tier"
done
[ "$(yq -r '.serviceMonitor.enabled' environments/staging/values.yaml)" = "true" ] \
  || fail "staging does not scrape app ServiceMonitors"
[ "$(yq -r '.prometheusRule.enabled' environments/staging/values.yaml)" = "true" ] \
  || fail "staging does not apply app PrometheusRules"

# Every chart the registry pins must be a version someone can find. Network-free:
# it checks the pins are semver, not that the tag exists.
for v in $(for f in apps/*.yaml; do yq -r '.chartVersion' "$f"; done | sort -u); do
  printf '%s' "$v" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' || fail "chartVersion $v is not semver"
done

# Every repository the ApplicationSet reads must be permitted by the app's
# AppProject. An unpermitted source makes the Application InvalidSpecError,
# and the sync column then reads Unknown — a failure that looks like Argo being
# slow rather than a policy rejection.
for f in apps/*.yaml; do
  name=$(yq -r '.name' "$f")
  project=clusters/staging/projects/$name.yaml
  [ -f "$project" ] || fail "$f has no AppProject"
  permitted=$(yq -r '.spec.sourceRepos[]' "$project")
  repos=$(yq -r '.spec.template.spec.sources[].repoURL' "$appset" | grep -v '{{' | sort -u)
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    printf '%s\n' "$permitted" | grep -qxF "$repo" || fail "$project does not permit $repo"
  done <<< "$repos"
done

echo "argo ok"
