# Deploy to DeployHero

Deploy a [DeployHero](https://deployhero.cloud) project from GitHub Actions, with **no DeployHero secret in your repository**, and wait until it is live.

The action asks GitHub for the job's OIDC token and trades it for a DeployHero token that:
- lasts 10 minutes;
- reaches one project;
- can only read and deploy it.

It then starts a deploy of the commit and follows it until it is live, has failed, or waits for a person.

## Usage

1. In the DeployHero console, open **Access** → **GitHub Actions** → **Add rule**. Choose the project, this repository and the branch. You can also pin a GitHub environment or a workflow file.
2. Add the workflow:

```yaml
name: Deploy
on:
  push:
    branches: [main]
permissions:
  id-token: write   # lets the job ask GitHub for its OIDC token
  contents: read
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: deployheroio/deploy-action@v1
        with:
          project: my-site
```

That's all: no `secrets.*`, nothing to rotate.

## Inputs

| Input | Default | |
|---|---|---|
| `project` | (required) | The project's slug or id. |
| `commit` | `${{ github.sha }}` | The commit to deploy. It must be on the rule's branch. |
| `wait` | `true` | Wait until the deploy settles. `false` only starts it. |
| `timeout-seconds` | `540` | How long to wait. The token lasts 10 minutes, so the most is 540. |
| `host` | `https://console.deployhero.cloud` | The console address. |
| `audience` | the host | The audience of GitHub's OIDC token, only when your installation's differs from the host. The console's Show workflow adds it when needed. |

## Outputs

| Output | |
|---|---|
| `status` | One of `started`, `live`, `failed`, `cancelled`, `needs_person` or `timeout`. |
| `rollout-id` | The rollout's id, when one started. |
| `plan-id` | The plan's id, when the planning agent analysed the commit first. |
| `url` | The project's primary address, once it is live. |

## What waits for a person

The token never has the `approve` scope. If a plan would take something offline, or would create a database or a Valkey, the plan waits in the console. The step then fails with `status=needs_person` and a link to the project, and the deploy continues once someone approves it there. A rollback is never started from CI.

## What is refused

Tokens are issued only for runs that match a rule. These are refused:
- `pull_request` and `pull_request_target`;
- `workflow_run`, and events anyone can cause on a public repository, such as `issue_comment`;
- refs that are not branches, and branches other than the rule's;
- a GitHub token that was already exchanged.

The full rules are in the [GitHub Actions guide](https://deployhero.cloud/developers/github-actions/).

## Links

- [GitHub Actions guide](https://deployhero.cloud/developers/github-actions/)
- [Access tokens and scopes](https://deployhero.cloud/developers/access/)
- [API reference](https://deployhero.cloud/api/)

Support: support@deployhero.cloud
