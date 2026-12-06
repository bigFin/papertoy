# Publishing PaperToy builds to a Cachix binary cache

Papertoy can publish its default, `.#audio`, and `.#desktop` closures to a
[Cachix](https://cachix.org) cache. Existing build and test workflows are unchanged.

## What runs where

`.github/workflows/publish-cache.yaml` runs on pushes to `master` and on manual
`workflow_dispatch`. In both cases the job runs only on `master` in
`bigFin/papertoy`, and only when `CACHIX_CACHE_NAME` is set. Keep the write token
in the `cachix-publish` environment, restricted to that branch. Pull requests
do not trigger this workflow.

The workflow builds on `ubuntu-latest` (x86_64 Linux) and passes only the
requested package outputs to the pinned Cachix action. Cachix publishes their
runtime dependencies as needed. The build itself does not receive the write token.

## Setup (cache owner)

These steps create or use remote resources, so only the cache owner runs them:

1. Create or select the binary cache in the Cachix dashboard and create a
   write token scoped to that cache.
2. Under the GitHub repository’s *Settings → Environments*, create
   `cachix-publish`. Restrict its deployment branches to `master`. Add
   `CACHIX_AUTH_TOKEN` as an environment secret, not a repository secret.
   For a self-signed cache, add `CACHIX_SIGNING_KEY` there too.
3. Under *Settings → Secrets and variables → Actions → Variables*, add
   `CACHIX_CACHE_NAME` with the cache name. Run **Publish Nix build cache** from
   `master` to verify the first upload.

## Use it

Once the first master run finishes:

```sh
nix build .#audio .#desktop \
  --extra-substituters https://<cache>.cachix.org \
  --extra-trusted-public-keys <cache>.cachix.org-1:<key>
```

or `cachix use <cache>` to add the substituter and key to your Nix config.

If `CACHIX_CACHE_NAME` is unset, the workflow is skipped. If the cache name is
set but the token is missing, the workflow directs you to add the missing
environment secret. The regular **Lint and build** workflow is unaffected.
