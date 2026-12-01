# Workflows

| File | Runs on | What it does |
|---|---|---|
| `ci.yml` | pull request, push to main | Fast checks in parallel: lint, config contract, Terraform tests, app + manifests + architecture examples, secret scan |
| `golden-path-test.yml` | pull request, push to main | Calls `golden-path.yml` as other repositories do: `local-ci` and the `microservices` and `event-driven` examples end to end on kind, the cloud examples rendered |
| `security-scan.yml` | pull request, push to main | Trivy (gates on HIGH/CRITICAL) and Checkov, SARIF to code scanning |
| `release.yml` | `vX.Y.Z` tag | Publishes the release and moves the `vX` tag |
| `golden-path.yml` | `workflow_call` | **Reusable, public**: the golden path other repositories call with `@v1` |

Shared setup (pinned tools and caches) is the composite action in
`../actions/setup-tools`.

## Naming

- File names are kebab-case and say what the workflow does; each workflow's
  `name:` is its file name without `.yml`, so the Actions tab matches the files.
- `golden-path.yml` is called by other repositories by path: renaming it breaks
  every caller, so it keeps its name within a major version.
- Job names (`lint`, `golden path (local-ci) / deploy + smoke (kind)`, ...)
  are the required status checks of the `main` ruleset: renaming a job means
  updating the ruleset in the same change.
