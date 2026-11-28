# foundry-argo

The Argo CD definitions for the foundry platform: the root Application, the
AppProjects, the ApplicationSet, the addons, and the app registry. Read at `main`.

## Deploying a version

`apps/<app>-<env>.yaml` carries the commit whose build runs. Bump one line, merge,
and the ApplicationSet re-renders that Application once the digest resolves:

```yaml
# apps/app1-staging.yaml
image:                                     # the deploy: the commit to run
  api: e54c26f7b26c6611ad7410ca673f3335f051708b
  web: 7acad192bb4df2928079ac71e1c9e023dc133f41
digest:                                    # resolved from it, never typed
  api: sha256:48dc4860202a69d2b69cfd728e71ecc43f958754a6a119b15ab6844dd9addac0
  web: sha256:bc670d347161ecbe6cda8f88b1af4b5e144c6854ddacab6cda78147524993313
```

A human edits `image.*`: the commit whose build should run. The `resolve`
workflow runs `scripts/resolve-digests.sh`, looks that commit's tag up in ECR,
and commits the digest it finds. The chart renders `digest.*`, because a tag can
move after review and a digest cannot — so the value someone reviews is a
commit, and the value the cluster runs is proof of that commit's build.

Locally, the same script with your own credentials:

```
./scripts/resolve-digests.sh
```

Nothing else needs to change for a deploy: not the app repository, not the
charts, not a chart tag.

## What lives here

Everything an Application renders: the chart tag and the digests in the
registry, the tier profile and environment envelope, and each app's own values
under `apps/values/<app>-<component>.yaml` — image repository, environment
entries and the *names* of the Secrets and keys it mounts. No Application reads
the app repository at all. It is read to be built, never to be deployed, so a
deploy cannot require a commit there and no Application reads one repository at
two revisions.

## The rule

| what | moves when | needs a tag |
|---|---|---|
| `charts/`, `go/`, `terraform/` in `foundry` | the chart or platform code changed | yes, `vX.Y.Z` |
| this repo: registry, envelope, profiles, projects | a deploy, a policy, an onboarding | no, a merge |

`chartVersion` in a registry file means only "which chart release". The
environment envelope and the tier profiles are here for the same reason as the
digests: they are configuration, and a chart tag has to mean the chart changed.
Before the split, the envelope shipped inside the tag, so one egress rule forced
a release and `Chart.yaml` recorded versions in which no chart had changed.

## Layout

```
apps/<app>-<env>.yaml      the registry: one file per app and environment
apps/values/<app>-<comp>.yaml    the app's own values: image, env, secret refs
clusters/staging/          what root applies
  appset.yaml              matrix over the registry → one Application per file
  projects/<app>.yaml      the tenancy boundary (namespace, no cluster-scoped)
  projects/platform.yaml   the only project that may create cluster-scoped things
  addons/                  platform addons: monitoring, storageclass
root/application.yaml      the seed, applied once by a human

addons/                    addon values
environments/<env>/values.yaml   platform-owned envelope; applied last
profiles/<tier>/values.yaml      poc | internal | external, beneath the envelope
```

Precedence, as Argo applies it:

```
chart defaults
  < apps/values/<app>-<component>.yaml      ← the app's own, now here
  < foundry-argo profiles/<tier>/values.yaml
  < environments/<env>/values.yaml          ← platform always wins
  < the registry's image digests             ← parameters beat valueFiles
```

## Adding an app

One file per environment under `apps/`, its own values under `apps/values/`
(one file per component), plus the AppProject under
`clusters/staging/projects/`. Both `image.api` and `image.web` are required even
for an app with `web: false`, because the template renders before the API-only
patch removes the web source.

The app's values file is not optional: the charts require `app.name` and
`image.repository`, and `app.name` arrives as a registry parameter while the
repository and the secret references come from that file. A registry entry with
no values file fails its render rather than deploying a pod that cannot pull.

## Why this repo is public

It holds hosts, ARNs and replica policy, and no secrets — the chart renders
`valueFrom.secretKeyRef`, so a secret value is never in values. Public means Argo
needs no credential to read it, and the platform keeps its three-link model.
