# Securing Every Dependency: JFrog Curation in an AWS CodeBuild Pipeline

A minimal, runnable companion to the blog post. It shows how to gate a
container build on **JFrog Curation** so that a package with a blocked policy
violation (a critical CVE, an immature release, a disallowed license, …) fails
the build *before* an image is ever pushed to a registry.

The security control is three things:

1. **Require the curated configuration.** The publishable CI build refuses to
   run unless the JFrog host, repo, user, and token are all set to real
   values. There is no fallback to public PyPI.
2. **Redirect pip** to a curated JFrog repository instead of public PyPI, so
   every `pip install` is evaluated by Curation.
3. **Gate the push** — publish the image only when the curated build (and
   therefore Curation) succeeded.

The sample application is intentionally trivial. The point is the pipeline.

![Architecture](architecture.png)

## Repository layout

```
.
├── build.sh                   # trigger: zip repo → S3 → start CodeBuild → wait
├── buildspec.yml              # CodeBuild entrypoint — wires the three phases
├── Dockerfile                 # pip install runs through the curated repo (secret mount)
├── requirements.txt           # happy-path deps (all pass Curation)
├── requirements-broken.txt    # blocked-path deps (pyyaml 5.3, CVE-2020-14343)
├── app.py                     # trivial sample app so the image runs
├── architecture.png/.drawio   # the diagram above (editable source)
└── scripts/
    ├── curated-config.sh      # shared: fail-closed config check, log redaction
    ├── setup.sh               # pre-build: config check, JFrog CLI, auth, pip redirect
    ├── docker-build.sh        # build: curated docker build + log capture
    └── post-build.sh          # gate: push on success, report block on failure
```

## How the gate works

`pip` is pointed at a JFrog **virtual** repo, which resolves through a
Curation-enabled **remote** repo:

- **Approved** package → served from cache (or fetched from the PyPI remote).
- **Blocked** package → JFrog returns **HTTP 403** → `pip install` fails → the
  Docker `RUN` layer fails → the build fails → the image is never pushed.

On a block, `post-build.sh` reads the failing package out of the build log and
queries JFrog to explain *why* it was blocked (policy, condition, CVE IDs),
then exits non-zero.

The gate fails closed:

- `setup.sh` and `docker-build.sh` both call `require_curated_config`. If
  `JFROG_HOST`, `JFROG_REPO`, `JFROG_USER`, or `JFROG_TOKEN` is unset, empty,
  still a `<placeholder>`, or malformed, the build stops before `docker build`.
- The Dockerfile has no default index. Its `pip install` step reads the index
  from a BuildKit secret mounted with `required=true`, so a build without the
  secret fails.
- `post-build.sh` pushes only when CodeBuild reports success **and**
  `docker-build.sh` left a pass marker, which it writes only after a curated
  build succeeded.

### How the token is handled

The JFrog token comes from AWS Secrets Manager. `docker-build.sh` writes a pip
config with the curated index URL to a `mktemp` file (mode 0600), passes it to
BuildKit with `--secret id=pipconf,src=...`, and deletes it on exit. BuildKit
mounts it at `/run/secrets/pipconf` only for the `pip install` step. The
token-bearing URL is not passed as a build arg, not written to an image layer
or the image history, and not written to `/tmp/build-env.sh`. Build output is
piped through a filter that strips credentials from any URL before it reaches
the console or `/tmp/docker-build.log`.

## Prerequisites

**JFrog Platform**
- A PyPI **virtual** repo (e.g. `curated-pypi`) aggregating a **remote** repo
  that proxies `pypi.org`.
- **Curation enabled** on the remote repo, with at least one policy — e.g.
  "Block Critical CVEs (CVSS ≥ 9.0)" and/or "Block Immature Packages".
- (For CVE detail in the failure report) **"Pass-through for Curation audit"**
  enabled on the remote repo, so `jf curation-audit` can analyze a blocked
  package without persisting it.
- An **access token** with permission to resolve from the repo and read the
  Curation audit API.

**AWS**
- An **Amazon ECR** repository for the output image.
- An **AWS CodeBuild** project (Linux, privileged mode for Docker) with an IAM
  role allowing: `ecr:GetAuthorizationToken`, push/pull to your ECR repo, and
  `secretsmanager:GetSecretValue` for the JFrog secret.
- An **AWS Secrets Manager** secret holding the JFrog token, with keys
  `username` and `access_token`.

## Configure

Set these in `buildspec.yml` (or as CodeBuild environment variables):

| Variable | Meaning | Example |
|---|---|---|
| `JFROG_HOST` | Your JFrog host | `yourcompany.jfrog.io` |
| `JFROG_REPO` | Curated virtual pip repo | `curated-pypi` |
| `AWS_DEFAULT_REGION` | Region of ECR + CodeBuild | `us-east-1` |
| `ECR_REPO` | Target ECR repo name | `curated-sample` |
| `IMAGE_TAG` | Image tag (override per build) | `latest` |

And point the `secrets-manager` block at your secret:

```yaml
secrets-manager:
  JFROG_USER:  "your-secret-name:username"
  JFROG_TOKEN: "your-secret-name:access_token"
```

## Run it

### Happy path (build passes)

Point your CodeBuild project at the source it should read (S3, CodeCommit,
GitHub, GitHub Enterprise, Bitbucket, or GitLab) and start a build.

If the project uses an **S3** source, `build.sh` does it in one command. It
zips the git-tracked files from your working tree, uploads the zip, starts the
build with `IMAGE_TAG` set, and waits for the result:

```bash
export CB_BUCKET=<source-bucket>              # S3 bucket of the project source
export CB_PROJECT=<codebuild-project>
export CB_S3_KEY=curation-gate/source.zip     # must match the project's source key
./build.sh demo-1                             # optional image tag
```

It exits 0 when the build succeeds and 1 otherwise. Your AWS credentials need
`s3:PutObject` on the source key and `codebuild:StartBuild` and
`codebuild:BatchGetBuilds` on the project. `build.sh` is the trigger only; the
pipeline itself is the three phase scripts that CodeBuild runs.

With the default `requirements.txt`, every dependency is approved and you
should see:

```
DOCKER BUILD SUCCESSFUL
ALL DEPENDENCIES APPROVED BY JFROG CURATION
...
PUSH SUCCESSFUL
```

The image lands in ECR.

### Blocked path (build fails at the gate)

Swap in the vulnerable manifest and start another build:

```bash
cp requirements-broken.txt requirements.txt
./build.sh blocked-1        # or start the build your usual way
```

`pyyaml==5.3` (CVE-2020-14343, CVSS 9.8) trips a "Block Critical CVEs" policy.
JFrog returns 403, the build fails, and `post-build.sh` reports the reason:

```
============================================
BLOCKED BY JFROG CURATION
============================================
  Package: pyyaml==5.3
  Policy:    Block Critical CVEs
  Condition: CVE with CVSS score of 9 or above
  Category:  security
  ...
============================================
PIPELINE FAILED — SKIPPING REGISTRY PUSH
============================================
```

No image is pushed. Restore `requirements.txt` to go back to the happy path.

### Missing configuration (build refuses to run)

Leave a curated setting empty or as a placeholder, for example
`JFROG_REPO: ""` or `JFROG_HOST: "<jfrog-host>"`, and start a build. The
pre-build phase stops before installing anything:

```
CONFIG ERROR: JFROG_REPO is unset or empty
============================================
CURATED CONFIGURATION MISSING OR INVALID
Refusing to build without the curated JFrog index.
============================================
```

The build phase is skipped, and `post-build.sh` reports:

```
BUILD DID NOT RUN — SETUP OR CONFIGURATION FAILED
See the pre_build phase output for the reason.
PIPELINE FAILED — SKIPPING REGISTRY PUSH
```

No image is built or pushed.

> Adjust the blocked example to match your Curation policies. If you use an
> "immature package" policy instead, pin a package version released within your
> policy window to trigger the block.

## Build locally (optional, not publishable)

The Dockerfile has no fallback index, so even a local build must be given a
pip config as the `pipconf` secret. To smoke-test the app image without the
pipeline, create a local config outside the repo and pass it in. It can point
at public PyPI or at your curated repo:

```bash
mkdir -p ~/.config/curation-sample
printf '[global]\nindex-url = https://pypi.org/simple\n' \
  > ~/.config/curation-sample/pip.local.conf

DOCKER_BUILDKIT=1 docker build \
  --secret id=pipconf,src="$HOME/.config/curation-sample/pip.local.conf" \
  -t curated-sample:local .
docker run --rm -p 8080:8080 curated-sample:local
# GET http://localhost:8080/  ->  {"status":"ok",...}
```

This local path is separate from the CI path: it is not run by
`buildspec.yml`, it uses a local tag, and nothing pushes it. Do not push a
locally built image. Only the CI build, with validated curated configuration,
is publishable.

The app binds to `0.0.0.0` by default so the published container port is
reachable. Override the bind address or port with the `APP_HOST` / `APP_PORT`
environment variables (e.g. `APP_HOST=127.0.0.1` for a loopback-only bind).

Note: a local build pointed at public PyPI does **not** go through Curation.
The gate applies when the `pipconf` secret points at the curated JFrog repo,
as it always does in CI.

## Notes

- `buildspec.yml` sets `shell: bash` on purpose. The build reads
  `${PIPESTATUS[0]}` to get the real build exit code through the
  redaction and `tee` pipe;
  CodeBuild's default `sh` does not support `PIPESTATUS`.
- Each phase script runs in its own subshell, so `setup.sh` writes the
  non-secret derived value `ECR_URI` to `/tmp/build-env.sh`, which the later
  scripts `source`. The JFrog token is read from the Secrets Manager
  environment in each phase and is never written to that file.
- The Docker build uses BuildKit (`DOCKER_BUILDKIT=1`) for secret mounts.
  CodeBuild's standard images ship a Docker version that supports it.
- All names here are placeholders. Nothing in this sample is tied to a
  specific account, host, or application.
- The base image is pulled from **ECR Public**
  (`public.ecr.aws/docker/library/python:3.11-slim`) rather than Docker Hub, so
  the build does not depend on an external registry. Note this is separate from
  the pip dependency flow: application packages (`requirements.txt`) are still
  resolved through the curated JFrog repo — that is the Curation gate the sample
  demonstrates.

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more
information.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE)
file.
