<!-- SPDX-License-Identifier: Apache-2.0 -->
# NeoSymbian/publish-action

Publishes NeoSymbian apps to [NeoStore](https://store.neosymbian.org) from GitHub Actions: it packs your built E32
images into a signed `.npk`, stamps its version and code, and uploads it. A push to `main` publishes to **Dev**, and a
tag `vX.Y.Z` publishes to **Stable**. The design is NeoSymbian/docs
[`apps/store-ci-publishing.md`](https://github.com/NeoSymbian/docs/blob/main/apps/store-ci-publishing.md) (NS19, ST18).
[NeoSymbian/publish-sample](https://github.com/NeoSymbian/publish-sample) is a whole repo that uses it.

## Use

First, in the NeoStore console, link the repo to your app (the repository, the workflow file, the Dev branch and the
Stable environment), register a CI key's public half, and store its seed as the secret `NEOSTORE_CI_KEY`
(`npk-pack keygen --out ci.key` prints the public half; the file holds the seed).

```yaml
on:
  push: { branches: [main], tags: ['v*'] }
permissions: { id-token: write, contents: read }
jobs:
  publish:
    runs-on: ubuntu-latest
    environment: ${{ startsWith(github.ref, 'refs/tags/') && 'neostore' || '' }}
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }          # the commit count
      # build the app's E32 image(s) with the toolchain image here
      - uses: NeoSymbian/publish-action@v1
        with: { package: out/npk, ci-key: '${{ secrets.NEOSTORE_CI_KEY }}' }
```

## Inputs

| Input | Default | What |
|---|---|---|
| `package` | (required) | A folder of `<key>.args` files, one `.args` file, or a ready `.npk` (uploaded as it is) |
| `channel` | from the ref | `dev` or `stable`: `refs/heads/*` gives `dev`, `refs/tags/v*` gives `stable` |
| `ci-key` | | The CI key's Ed25519 seed (64 hex digits), from a secret; needed for `.args` |
| `token` | | A NeoStore API token (`nst_...`) instead of the job's OIDC token, e.g. from a CI that isn't GitHub's |
| `notes` | the release body or the tag message | Release notes, shown as "What's new" (at most 4 KB) |
| `store-url` | `https://store.neosymbian.org` | The server, and the OIDC audience |
| `npk-pack-version` | `v1` | The npk-pack release to download; its sha256 is pinned in [`npk-pack.pins`](npk-pack.pins) |
| `npk-pack` | | A local npk-pack instead of the download |

**The `.args` files** are npk-pack's arguments, one per line, with paths relative to the file's folder. The NeoSymbian
build writes one per package into `out/npk` (from `rust/npk.toml` and `exes.txt`), next to the EXE images:

```
--key
hello
--uid
0xE1000001
--version
0.1.0
--code
1
--name
Hello
--app
HELLO.EXE
--exe
HELLO.EXE=hello.exe
```

**Version and code.** A tag `vX.Y.Z` gives version `X.Y.Z`. A branch gives `MAJOR.MINOR.<commit count>`, with
`MAJOR.MINOR` from the `.args` file's `--version` (your `npk.toml`). The code is the commit time in UTC, `YYMMDDHHMM`.
The action passes both to npk-pack after the file's own values, which they replace. The store refuses a code that
isn't higher than the last one on that channel.

## What it does
1. Downloads `npk-pack` from NeoSymbian/store's release `npk-pack-<version>` (Linux x86_64 or arm64) and checks its
   sha256 against the pin in this repo. An unpinned version is refused.
2. Packs each `.args` with the stamped version and code, signed by `ci-key`:
   `npk-pack <the .args lines> --version V --code C --seed /dev/stdin --out DIR`, the seed on stdin.
3. Gets the job's OIDC token for the audience `store-url` (or uses `token`).
4. `POST <store-url>/v1/ci/releases?channel=dev|stable` with the `.npk`, `Authorization: Bearer <token>`, the notes in
   `X-Neo-Notes` (base64) and, with an API token, `X-Neo-Source` (the commit's tree URL).
5. Writes the store's answer (app, version, code, channel, `approved` or `review`, the release's URL) into the job
   summary. A refused upload prints the store's problem lines and fails the step.

## Security model
- **Two keys, two jobs.** The CI key signs the package (`META/SIGNATURE`); OIDC or an API token only authorises the
  upload. A leaked token can upload only what a valid CI key signed, and a leaked CI key can't upload without your
  repo's OIDC token or an API token. A CI key signs only the apps of its repo link, and you can revoke it alone.
- **OIDC is bound to the repo.** The store matches the token's `repository_id` (not the name, so a re-created repo of
  the same name gets nothing), the workflow file, and the ref: Dev only from a push to the Dev branch, Stable only from
  a `v*` tag in the link's environment (`neostore`), so the environment's required reviewers and tag rules guard Stable
  too. Third-party Stable releases are always reviewed by NeoStore.
- **Secrets stay out of logs, argv and disk.** The seed and tokens are masked, the seed reaches npk-pack on a pipe and
  the bearer reaches curl through `--config -`.
- **The binary is pinned.** The action runs npk-pack only if its sha256 matches the pin committed here; pin the action
  itself by commit sha if you want to review every change to it.

## Maintaining
- A new npk-pack: tag `npk-pack-vN` in NeoSymbian/store (its `npk-pack release` workflow publishes the binaries), then
  `tools/pin.sh vN`, check the self-test, commit, and move the `v1` tag (or make `vN`).
- The self-test (`.github/workflows/test.yml`) runs the action against `test/mock-store.py`, with npk-pack built from
  NeoSymbian/store and a throwaway key.

Licence: Apache-2.0.
