# gh-repo-baseline

Applies a standard set of settings, team access and rulesets to a GitHub organisation repository, from one script and an INI file.

Run it as often as you like. It compares the repository with your configuration and writes only the differences.

Version 1.0.1.

## Before first use

This version has been tested against a simulated `gh` CLI on bash 5.2, and launched from zsh and sh. It has **not** been run against real GitHub or on bash 3.2.

Try it on a sandbox repository first and run it twice. The second run should report `changed=0`.

## Requirements

| Requirement | Detail |
|---|---|
| Shell | bash 3.2 or later. You can start the script from zsh or sh, and it switches to bash |
| GitHub CLI | `gh`, installed and authenticated ([install guide](https://cli.github.com)) |
| Permissions | Admin on the repository. Creating one also needs permission to create repositories in the organisation |
| Teams | Must already exist in the organisation |
| GitHub plan | Rulesets on private repositories need a paid plan. Push rulesets need Team or Enterprise. `internal` visibility and `evaluate` enforcement need Enterprise |

No `jq`, `yq` or Python is needed.

## Install

```bash
chmod +x gh-repo-baseline.sh
gh auth login
gh auth status
```

On Windows, run it inside WSL, with `gh` installed and authenticated in that distribution.

For GitHub Enterprise Server or GHE.com, set the host first:

```bash
export GH_HOST=github.example.com
gh auth login --hostname "$GH_HOST"
```

For unattended runs, `gh` reads a token from the `GH_TOKEN` environment variable. Never put a token in the INI file.

## Files

| File | Purpose |
|---|---|
| `gh-repo-baseline.sh` | The script, including the built-in defaults |
| `repo-baseline.example.ini` | A short, typical override file. Start here |
| `repo-baseline.full.ini` | Every supported option, with comments |

## First run

1. Copy the example and set the organisation, repository and teams.

   ```bash
   cp repo-baseline.example.ini customer.ini
   ```

2. Preview. Nothing is written to GitHub.

   ```bash
   ./gh-repo-baseline.sh -c customer.ini --dry-run
   ```

3. Apply with rulesets switched off, so you can push the initial content directly.

   ```bash
   ./gh-repo-baseline.sh -c customer.ini --enforcement disabled
   ```

4. Push the initial content, including `.github/CODEOWNERS` and any workflows.

5. Add your workflow job names to `status_checks`, then apply in full.

   ```bash
   ./gh-repo-baseline.sh -c customer.ini
   ```

On a repository that already has content, skip steps 3 and 4.

If the repository does not exist and `create_if_missing = true`, a dry run can only report that it would be created.

## Command line

| Option | Description |
|---|---|
| `-c`, `--config FILE` | INI file that overrides the defaults |
| `-o`, `--owner ORG` | Organisation. Overrides the file |
| `-r`, `--repo NAME` | Repository. Overrides the file |
| `-n`, `--dry-run` | Show what would change |
| `--enforcement MODE` | Set **every** ruleset to `active`, `disabled` or `evaluate` |
| `--log-dir DIR` | Log directory. Default `./logs` |
| `--print-defaults` | Print the built-in defaults |
| `--version` | Print the version |
| `-h`, `--help` | Show help |

One file can serve several repositories:

```bash
for repo in lza-config-preprod lza-config-prod; do
  ./gh-repo-baseline.sh -c customer.ini --repo "$repo" --dry-run
done
```

## Configuration

### How files combine

The built-in defaults load first, then your file. Your value wins, key by key.

- Only include what differs.
- Lists are replaced, not merged. To remove one rule, list the rules you want to keep.
- A new `[ruleset "name"]` section adds a ruleset.
- An unknown section or key stops the run before anything is written.

### Syntax

```ini
# Comments go on their own lines.
[repository]
owner = example-org
allow_forking = false

[ruleset "protect-main"]
rules = deletion, non_fast_forward, pull_request
```

Booleans are `true` or `false`. A space followed by `#` or `;` starts a comment, so values cannot contain that sequence.

### `[repository]`

A blank value leaves the setting as it is on GitHub.

| Key | Default | Values and notes |
|---|---|---|
| `owner` | blank | Organisation. Required here or with `--owner` |
| `name` | blank | Repository. Required here or with `--repo` |
| `create_if_missing` | `false` | Creates the repository with an initial commit |
| `visibility` | `private` | `private`, `internal`, `public`. Blank creates a private repository |
| `change_visibility` | `false` | Must be `true` to change the visibility of an existing repository |
| `description` | blank | Free text |
| `default_branch` | `main` | The branch must already exist |
| `allow_forking` | `false` | Boolean |
| `has_issues` | `false` | Boolean |
| `has_wiki` | `false` | Boolean |
| `has_projects` | `false` | Boolean |
| `has_discussions` | `false` | Boolean |
| `allow_squash_merge` | `true` | At least one merge method must be `true` |
| `allow_merge_commit` | `false` | Boolean |
| `allow_rebase_merge` | `false` | Boolean |
| `allow_auto_merge` | `false` | Boolean |
| `allow_update_branch` | `true` | Offers to update pull request branches that are behind |
| `delete_branch_on_merge` | `true` | Boolean |
| `squash_merge_commit_title` | `PR_TITLE` | `PR_TITLE`, `COMMIT_OR_PR_TITLE` |
| `squash_merge_commit_message` | `PR_BODY` | `PR_BODY`, `COMMIT_MESSAGES`, `BLANK`. Needs a title |

### `[security]`

| Key | Default | Values and notes |
|---|---|---|
| `vulnerability_alerts` | `true` | Dependabot alerts. Blank leaves them as they are |

### `[actions]`

| Key | Default | Values and notes |
|---|---|---|
| `manage` | `true` | `false` leaves all Actions settings alone |
| `allowed_actions` | `selected` | `all`, `local_only`, `selected` |
| `sha_pinning_required` | `true` | Actions must be referenced by full commit SHA |
| `github_owned_allowed` | `true` | Used when `selected` |
| `verified_allowed` | `false` | Used when `selected` |
| `patterns_allowed` | `aws-actions/configure-aws-credentials@*` | Used when `selected`. Blank means an empty list |
| `default_workflow_permissions` | `read` | `read`, `write` |
| `can_approve_pull_request_reviews` | `false` | Boolean |

### `[teams]`

One line per team: `team-slug = permission`.

Permissions are `pull`, `triage`, `push`, `maintain` and `admin`. No teams are set by default.

### `[ruleset "name"]`

The name identifies the ruleset on GitHub. The fallback applies to rulesets you add, and to any key you set to blank.

| Key | Fallback | Values and notes |
|---|---|---|
| `enabled` | `true` | `false` makes the script skip this ruleset |
| `target` | `branch` | `branch`, `tag`, `push` |
| `enforcement` | `active` | `active`, `disabled`, `evaluate` |
| `include` | none | Ref patterns. Required for `branch` and `tag` |
| `exclude` | none | Ref patterns |
| `bypass_teams` | none | `team-slug` or `team-slug:mode` |
| `rules` | none | Required. See below |
| `required_approving_review_count` | `1` | Whole number |
| `dismiss_stale_reviews_on_push` | `true` | Boolean |
| `require_code_owner_review` | `false` | Boolean |
| `require_last_push_approval` | `true` | Boolean |
| `required_review_thread_resolution` | `true` | Boolean |
| `allowed_merge_methods` | `squash` | `merge`, `squash`, `rebase` |
| `strict_required_status_checks` | `true` | Branch must be up to date before merging |
| `status_checks` | none | Workflow job names. While blank, the rule is left out |
| `status_check_integration_id` | any source | `15368` is GitHub Actions |
| `restricted_file_extensions` | none | For `file_extension_restriction` |
| `restricted_file_paths` | none | For `file_path_restriction` |
| `max_file_size_mb` | none | For `max_file_size` |
| `max_file_path_length` | none | For `max_file_path_length` |

| Target | Available rules |
|---|---|
| `branch`, `tag` | `creation`, `update`, `deletion`, `non_fast_forward`, `required_linear_history`, `required_signatures`, `pull_request`, `required_status_checks` |
| `push` | `file_extension_restriction`, `file_path_restriction`, `max_file_size`, `max_file_path_length` |

`pull_request` and `required_status_checks` are intended for branch rulesets.

Bypass modes are `pull_request` (branch only, and the branch default), `always` (the default elsewhere) and `exempt`.

## Default rulesets

| Ruleset | Protects | Effect |
|---|---|---|
| `protect-main` | Default branch | Pull request with 2 approvals, code owner review, signed commits, linear history, squash only, no deletion or force push |
| `protect-release-tags` | `v*` tags | No moving, deleting or force pushing |
| `block-sensitive-files` | All pushes | Blocks key, certificate store, state and zip files, and files over 5 MB |

Two points catch people out.

Code owner review does nothing until the repository has a `CODEOWNERS` file, which this script does not create.

Every contributor needs commit signing. With SSH keys:

```bash
git config --global gpg.format ssh
git config --global user.signingkey ~/.ssh/id_ed25519.pub
git config --global commit.gpgsign true
```

Then add the public key to GitHub as a signing key.

## What the script changes and leaves alone

| Item | Behaviour |
|---|---|
| Settings in the configuration | Manual changes are overwritten |
| Rulesets in the configuration | Rules and bypass list are replaced to match |
| Rulesets not in the configuration | Left alone, with a `[WARN]` |
| Renamed ruleset | A new one is created. Delete the old one by hand |
| Removed ruleset section | Nothing is deleted. To switch one off, use `enforcement = disabled` |
| Removed team line | The team keeps its access |
| Organisation rulesets | Not read or changed |
| Files in the repository | Not changed |

## Logs

Output goes to the terminal and to a file at the same time:

```
logs/gh-repo-baseline_YYYYMMDD-HHMMSS_PID.log
```

Every entry has the same shape, in UK time:

```
2026-12-17T10:15:30+0000 [INFO] Unchanged: repository settings
2026-12-17T10:15:31+0000 [WARN] Ruleset "old-rules" exists on the repository but not in the config. Left unchanged.
2026-12-17T10:15:32+0000 [INFO] Summary: changed=1 unchanged=13 failed=0 warnings=1
```

A dry run reports `would_change` in place of `changed`.

```bash
grep -E '\[(WARN|ERROR)\]' logs/*.log
```

Add `logs/` to `.gitignore` if you run the script from inside a repository.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | A change failed, or the repository could not be read or created |
| 2 | Bad option or configuration. Nothing was changed |
| 3 | Missing prerequisite or permission, or the repository is archived |
| 130 | Interrupted |

After a failure, fix the cause and run again. Completed changes are detected and skipped.

## Troubleshooting

| Message or symptom | Action |
|---|---|
| `'gh' was not found` | Install the GitHub CLI and check it is on your `PATH` |
| `gh is not authenticated` | Run `gh auth login`, with `--hostname` for Enterprise hosts |
| `was not found, or you cannot see it` | Check the names and your access, or set `create_if_missing = true` |
| `Admin permission on ... is required` | Ask for admin on the repository |
| `unknown key` | Check the spelling against the tables above |
| `cannot find bypass team` | Create the team or correct the slug |
| Ruleset fails with HTTP 403 or 422 | Check your GitHub plan supports it. `enabled = false` skips it |
| Repository settings fail, mentioning forking | Organisation policy controls it. Set `allow_forking =` (blank) |
| Actions settings fail with HTTP 409 | An organisation policy may be overriding them. Set `manage = false` |
| `exists 2 times` | Delete the duplicate ruleset in GitHub |
| `bad interpreter` or `$'\r'` errors | The script has Windows line endings: `sed -i 's/\r$//' gh-repo-baseline.sh` |

For the last item, `*.sh text eol=lf` in `.gitattributes` stops it recurring. On macOS, `sed -i` needs an empty argument: `sed -i ''`.
