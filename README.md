# Securing Every Dependency: JFrog Curation in an AWS CodeBuild Pipeline

A runnable companion to the AWS DevOps Blog post *Enforcing zero-trust
dependency policies in AWS CodeBuild with JFrog Curation*. It shows how to gate
a container build on **JFrog Curation** so that a package with a blocked policy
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

The application being built is a small but real AI agent, the **Restaurant
Finder Agent** (see [The sample application](#the-sample-application)). Its
dependency tree of about 60 pinned Python packages gives Curation something
realistic to evaluate. The point of the sample is the pipeline, not the agent.

![Architecture](architecture.png)

## Repository layout

```
.
├── build.sh                   # trigger: zip repo → S3 → start CodeBuild
├── buildspec.yml              # CodeBuild entrypoint — wires the three phases
├── Dockerfile                 # pip install runs through the curated repo (secret mount)
├── .dockerignore              # keeps pipeline files out of the image
├── requirements.txt           # happy-path deps, the real app's pinned set
├── requirements-broken.txt    # same set with pyyaml 5.3 (CVE-2020-14343)
├── app.py                     # sample app: HTTP API, the container entry point
├── main.py                    # sample app: interactive CLI chat
├── restaurant_agent/          # sample app: Strands agent and its tools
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
zips the git-tracked files, uploads the zip, and starts the build with
`IMAGE_TAG` set.

Put your values in `build.local.env` next to `build.sh` (git ignores it):

```bash
AWS_PROFILE="default"
BUCKET="<codebuild-source-bucket>"     # S3 source of the CodeBuild project
S3_KEY="curation-gate/source.zip"      # must match the project's source key
PROJECT="<codebuild-project>"
REGION="us-east-1"

# Filled into the uploaded copy of buildspec.yml; the tracked file keeps
# its placeholders
JFROG_HOST="yourcompany.jfrog.io"
JFROG_REPO="curated-pypi"
ECR_REPO="curated-sample"
JFROG_SECRET_ID="your-secret-name"
```

Then:

```bash
./build.sh              # happy path
./build.sh break        # blocked path (see below); --break, fail, --fail also work
./build.sh safe demo-1  # happy path with image tag demo-1
```

It prints the build ID and a console link. Your AWS credentials need
`s3:PutObject` on the source key, `codebuild:StartBuild` on the project, and
`sts:GetCallerIdentity`. `build.sh` is the trigger only; the pipeline itself is
the three phase scripts that CodeBuild runs.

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

Start a build with the vulnerable manifest:

```bash
./build.sh break
```

`build.sh break` uploads `requirements-broken.txt` as `requirements.txt`
without changing your working tree. Without `build.sh`, run
`cp requirements-broken.txt requirements.txt` and start a build your usual way.

`requirements-broken.txt` is identical to `requirements.txt` except for one
line: `pyyaml==5.3` (CVE-2020-14343, CVSS 9.8), which trips a "Block Critical
CVEs" policy.
JFrog returns 403, the build fails, and `post-build.sh` reports the reason:

```
============================================
BLOCKED BY JFROG CURATION
============================================
  Package:        PyYAML==5.3
  Policy:         Block Critical CVEs
  Condition:      CVE with CVSS score of 9 or above
  Category:       security
  Vulnerabilities:
    - CVE-2020-14343 ...
  Remediation:
    <compliant version recommended by curation-audit>

  Audit log:      https://<jfrog-host>/ui/admin/curation/audit
============================================
PIPELINE FAILED — SKIPPING REGISTRY PUSH
============================================
```

No image is pushed. If you copied the file by hand, run
`git checkout requirements.txt` to go back to the happy path.

If the build fails for a reason other than a Curation block (for example a
Dockerfile error or an invalid tag), `post-build.sh` says so and prints the
error lines from the build output instead:

```
============================================
BUILD FAILED — NOT A CURATION BLOCK
============================================
  Reason (from the build output):
    ERROR: failed to build: ...
```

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
docker run --rm -p 127.0.0.1:8080:8080 curated-sample:local
curl -s localhost:8080/health   # {"status":"healthy",...}
```

To use `/chat` from the container, pass AWS credentials with Amazon Bedrock
access, for example
`-e AWS_REGION -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_SESSION_TOKEN`.

This local path is separate from the CI path: it is not run by
`buildspec.yml`, it uses a local tag, and nothing pushes it. Do not push a
locally built image. Only the CI build, with validated curated configuration,
is publishable.

The app binds to `0.0.0.0` inside the container by default so the published
port is reachable; the `-p 127.0.0.1:...` mapping keeps it on your machine. Override the bind address or port with the `APP_HOST` / `APP_PORT`
environment variables (e.g. `APP_HOST=127.0.0.1` for a loopback-only bind).

Note: a local build pointed at public PyPI does **not** go through Curation.
The gate applies when the `pipconf` secret points at the curated JFrog repo,
as it always does in CI.

## The sample application

The **Restaurant Finder Agent** is a [Strands Agents](https://github.com/strands-agents/sdk-python)
agent backed by an Amazon Bedrock model. It finds restaurants, checks the
weather for outdoor dining, gives directions, and translates menu items, using
free public APIs that need no API keys:

| Tool | Data source |
|---|---|
| `find_restaurants` | OpenStreetMap Overpass (falls back to built-in sample data if unreachable) |
| `get_weather` | wttr.in |
| `get_directions` | OSRM, with Nominatim geocoding |
| `translate_menu_item` | the agent's model (no external API) |

### Run it without a container

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt      # Python 3.11+

python main.py                       # interactive chat in the terminal
python app.py                        # HTTP API on port 8080
```

### HTTP API

| Method | Path | Needs Bedrock | Description |
|---|---|---|---|
| GET | `/` | no | Service info |
| GET | `/health` | no | Health check |
| POST | `/restaurants` | no | `{"city": "Barcelona", "cuisine": "sushi", "limit": 5}` |
| GET | `/weather/{city}` | no | Current weather and an outdoor-dining hint |
| POST | `/directions?from_place=...&to_place=...` | no | Walking and driving distance and time |
| POST | `/chat` | yes | `{"message": "Find sushi in Barcelona and check the weather"}` |

```bash
curl -s -X POST localhost:8080/chat -H 'content-type: application/json' \
  -d '{"message":"Find me a good sushi place in Barcelona and tell me the weather there"}'
```

### Configuration

| Variable | Default | Meaning |
|---|---|---|
| `BEDROCK_MODEL_ID` | `us.anthropic.claude-sonnet-4-20250514-v1:0` | Bedrock model or inference profile |
| `AWS_REGION` | `us-east-1` | Region for Bedrock |
| `APP_HOST` / `APP_PORT` | `0.0.0.0` / `8080` | Bind address and port for `app.py` |
| `RESTAURANT_AGENT_USER_AGENT` | sample identifier | User-Agent sent to the public APIs; set your own |

`/chat` and `main.py` need AWS credentials allowed to call
`bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream`, with model
access enabled for the chosen model. The public APIs have usage limits;
Nominatim allows about one request per second.

The API has no authentication. Keep it on your machine or a private network,
or put authentication in front of it before exposing it.

### Relation to the real application

`requirements.txt` is the real application's dependency set, pinned from a
build in which Curation approved every version. That includes
`bedrock-agentcore`, which the real application uses for its Amazon Bedrock
AgentCore deployment. This sample stops at pushing the image to Amazon ECR and
does not include the AgentCore deployment.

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
