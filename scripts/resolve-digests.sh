#!/usr/bin/env bash
#
# Resolve each registry entry's declared commit to the digest that commit's build
# published, and write it into the `digest:` block the ApplicationSet reads.
#
#   image.api: c01cb3d...      <- what a deploy changes: a commit on the app's main
#   digest.api: sha256:1448... <- resolved from it here, never typed by hand
#
# The digest is what the chart renders, because a tag can move after review and a
# digest cannot. That is why the two are separate fields rather than one: the
# human-facing value is a commit, and the deployed value is proof of it.
#
# No credentials of its own: it uses whatever AWS identity the caller has, which
# in CI is an OIDC role that may only describe images.
set -euo pipefail
cd "$(dirname "$0")/.."

region="${AWS_REGION:-ap-southeast-2}"

command -v yq >/dev/null || { echo "yq is required"; exit 1; }
command -v aws >/dev/null || { echo "aws is required"; exit 1; }

fail() { echo "FAIL: $*" >&2; exit 1; }

changed=0
for f in apps/*.yaml; do
  app=$(yq -r '.name' "$f")
  env=$(yq -r '.env' "$f")

  for component in api web; do
    sha=$(yq -r ".image.$component // \"\"" "$f")
    case "$sha" in
      ""|null) fail "$f has no image.$component" ;;
    esac
    printf '%s' "$sha" | grep -qE '^[0-9a-f]{40}$' \
      || fail "$f image.$component is '$sha': want a full commit sha, not a digest or a tag"

    # The repository is declared once, in the component's values file.
    repo_url=$(yq -r '.image.repository' "apps/values/$app-$component.yaml")
    repo=${repo_url##*/}

    digest=$(aws ecr describe-images --region "$region" --repository-name "$repo" \
      --image-ids "imageTag=$sha" --query 'imageDetails[0].imageDigest' --output text 2>/dev/null) \
      || fail "no image $repo:$sha in $region"

    case "$digest" in
      sha256:*) ;;
      *) fail "$repo:$sha resolved to '$digest', which is not a digest" ;;
    esac

    if [ "$(yq -r ".digest.$component // \"\"" "$f")" = "$digest" ]; then
      echo "$app-$env $component: $sha unchanged"
      continue
    fi
    yq -i ".digest.$component = \"$digest\"" "$f"
    echo "$app-$env $component: $sha -> ${digest}"
    changed=1
  done
done

[ "$changed" = "1" ] && echo "resolved; commit the digest block" || echo "nothing to resolve"
