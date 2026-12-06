# gh-release-signing

Signs Windows release files on a GitHub-hosted runner with a Certum SimplySign cloud certificate.
It has three parts:

- a reusable workflow, `.github/workflows/sign.yml`, that a repository's release workflow calls;
- the runner scripts: `scripts/SimplySign-Ci.ps1` logs in, `scripts/Sign-ReleaseFiles.ps1` signs;
- a GitHub CLI extension, `gh release-signing approve`, that the owner runs locally to approve
  the signing job and type the phone code.

Repositories keep no copy of any of it.

## How a signed release runs

1. The calling workflow builds the unsigned files and uploads them as an artifact.
2. `sign.yml` waits for the `code-signing` environment approval. Only the owner can give it.
3. The job installs the pinned SimplySign Desktop, opens its login window, and waits for the
   owner's one-time phone code. The code arrives in an environment variable named for the run
   attempt, `SIMPLYSIGN_CODE_<run id>_<attempt>`: the "mailbox".
4. `gh release-signing approve` asks for the approval and the code, and puts the code in the
   mailbox. The job masks the code and deletes the mailbox as soon as it reads it. Then it logs
   in, signs every matching file with an RFC 3161 Certum timestamp (also the ones inside the NuGet
   packages it was given, which then get a NuGet author signature), checks each signature against
   the certificate thumbprint, and uploads the signed files as a new artifact.
5. At the end the job removes any leftover mailboxes and stops SimplySign.

Nothing stored in GitHub can sign on its own: every signing needs a fresh phone code that works
once, for about 30 seconds. Only collaborators, or tokens with Environments read on the calling
repository, can read the mailbox through the API. In workflows, only jobs past the owner's
approval get the environment's secrets. Watching a public run shows when a code is sent, but not
the code.

## Use it in a repository

```yaml
jobs:
  build:
    # ... builds the files and uploads them as the artifact "unsigned-release"

  sign:
    needs: build
    uses: kkolodziejczak/gh-release-signing/.github/workflows/sign.yml@main
    secrets: inherit    # without it the job sees no secrets, not even its environment's
    permissions:
      contents: read
      id-token: write   # lets sign.yml find its own commit and check out its scripts
    with:
      artifact: unsigned-release
      files: "*.exe"            # default; ';'-separated patterns, searched in every folder of the artifact
      packages: ""              # default; for example "*.nupkg" to sign them and their matching files
      signed-artifact: signed-release
      retention-days: 7

  release:
    needs: sign
    # downloads "signed-release"; ${{ needs.sign.outputs.thumbprint }} is the signing certificate
```

Sign executables before packing them into a zip or installer, and compute hashes after signing.
Every pattern must match at least one file, so a typo fails the job instead of shipping unsigned.

To sign a library both as a DLL and as a package, pack it unsigned and pass the package:
`files: "MyApp.exe;MyLibrary.dll"` with `packages: "*.nupkg"` signs `MyApp.exe` wherever it is,
`MyLibrary.dll` inside each package, and then each package, all in one approval. A package that is
already signed is refused, because rewriting its files would break that signature.

#### Try the signing script locally

`scripts/Sign-ReleaseFiles.ps1` runs on any Windows computer with the Windows SDK and the .NET 9 SDK
or later (earlier SDKs cannot sign packages with a SHA-256 certificate fingerprint).
With a throwaway certificate it runs every step and then stops at the final check, because the
certificate is not trusted:

```powershell
$cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=signing test' -CertStoreLocation Cert:\CurrentUser\My
.\scripts\Sign-ReleaseFiles.ps1 -Root .\some-folder -Files 'app.exe;Library.dll' -Packages '*.nupkg' -Thumbprint $cert.Thumbprint
Remove-Item "Cert:\CurrentUser\My\$($cert.Thumbprint)" -DeleteKey
```

### One-time setup per repository

1. Create the `code-signing` environment. Add the owner as required reviewer, and allow
   deployments only from the release tags (for example `v*.*.*`) and the default branch.
2. Add two environment secrets:
   - `CERTUM_EMAIL`: the SimplySign account e-mail.
   - `MAILBOX_TOKEN`: a fine-grained token with Environments read and write on that repository.
     One token can cover several repositories; add the repository to the token's access list.

### One-time setup per computer

```powershell
gh extension install kkolodziejczak/gh-release-signing
```

On Windows, gh runs the extension through Git Bash, which starts Windows PowerShell. Update it
with `gh extension upgrade release-signing`.

## Sign a release

Push the release tag, then run this in the repository's folder and keep the window open:

```powershell
gh release-signing approve -Tag vX.Y.Z
```

Release tags are `vX.Y.Z`, or `vX.Y.Z.W` for a project whose version copies another's and adds
its own fourth number (`v0.15.8.1` follows `v0.15.8`), each optionally with a prerelease label
(`v0.15.8-alpha.1`).

It shows what you would sign and asks you to approve: the repository, version, branch (for a
tag, whether its commit is on the default branch), commit, who started the run, the commits since
the previous release tag, and the exact files to sign with their versions. It lists the files by
reading the `artifact`, `files` and `packages` inputs the calling workflow (or a reusable workflow
of the same repository that it calls) passes to `sign.yml`, and downloading that artifact to a
temporary folder. Downloading a large artifact can take a few minutes; meanwhile grey lines say
which step is running and how much of the artifact has arrived. The version comes from the pushed
tag, else a release tag at the run's commit, else a version in the run's title (set one with `run-name:` for runs started by hand), else the
one version all files carry; files whose version differs are shown in red. Answering anything but `y` rejects the signing deployment, so
the run stops without signing. With `-Tag`, it refuses a run that is not the push of that tag.
About a minute later it beeps and asks for the SimplySign phone code. Type the digits; the code
shows in large digits grouped `123 456`, as in the phone app, and Enter sends it. If the runner
does not pick the code up within 30 seconds, it withdraws the code and asks for a fresh one.

If the code expired or the login failed, run `gh run rerun <run-id> --failed`, then
`gh release-signing approve -RunId <run-id> -Tag vX.Y.Z`. Pass `-Workflow <file>` when the calling
workflow is not `release.yml`.

With a fine-grained `gh` token, the extension needs Actions read, Contents read, Deployments read
and write, and Environments read and write on the repository. Without Deployments write it tells
you to approve on the run page and still asks for the code.

### Instructions for agents

Every repository that signs through this workflow carries this section in its `AGENTS.md`, so a
coding agent starts the approval script for the owner instead of asking them to:

````markdown
### Starting the approval for the owner

As soon as you start a release run (push the tag or start the workflow), also start the approval
script for the owner; don't wait for the build, and don't ask them to run it. It follows the run
and prompts the owner when signing needs them. Open it in its own window, from this repository's
folder:

```powershell
Start-Process powershell.exe -WorkingDirectory (Get-Location) -ArgumentList '-NoExit', '-Command', 'gh release-signing approve -Tag vX.Y.Z'
```

- Pass `-RunId <id>` after a rerun, and `-Workflow <file>` when the calling workflow is not
  `release.yml`.
- If `gh extension list` does not show `release-signing`, run `Approve-ReleaseSigning.ps1` from a
  local clone of gh-release-signing instead (`-NoExit -ExecutionPolicy Bypass -File <path> …`),
  still with this repository's folder as the working directory.
- Never answer its prompts or type the code yourself. Tell the owner the window is open, then wait
  for the run to finish in the background and report its result.
````

## Maintenance

- **Yearly certificate renewal:** update `SIGNING_CERT_THUMBPRINT` in `sign.yml`, then run the
  self-test. Every repository picks it up from `main`.
- **Expired mailbox token:** replace the `MAILBOX_TOKEN` secret in each repository.
- **Self-test:** `gh workflow run self-test.yml -R kkolodziejczak/gh-release-signing`, then
  `gh release-signing approve -Workflow self-test.yml` in this repository's folder. It signs and
  runs a throwaway executable, and signs and verifies a throwaway NuGet package, through
  `sign.yml`. This repository needs its own `code-signing` environment for it.
- Signing jobs in one repository run one at a time. A run waiting for approval holds that queue,
  so reject runs you will not sign. Approve signing, or rerun failed jobs, before the calling
  workflow's artifacts expire.
- Typing into SimplySign's login window depends on the runner's desktop. If that becomes
  unreliable, consider a self-hosted runner.
