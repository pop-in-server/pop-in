# Contributing

Thanks for helping. pop-in is a small set of bash scripts on top of Dokku, and the goal is to keep it
readable in one sitting.

## Ground rules

- **Small is a feature.** Prefer a few lines in an existing script over a new abstraction or dependency.
- **Safe to re-run.** Every script checks before it changes anything. Keep it that way.
- **Never overwrite user config.** Write a file only if it doesn't exist, or if pop-in owns it.
- **Validate names.** Anything that ends up in a path or a root command goes through `valid_name`
  (`lib/common.sh`). `sudo` lets the MCP user call `pop-in add|link|run|host|db|env|rollback` directly, so the CLI is the
  trust boundary, not the MCP server.

## Writing a module

The easiest way to contribute.

1. `cp -r modules/_template modules/<name>`
2. Set `MODULE_DESC` and fill in `module_install` / `module_remove`. Use the helpers in `lib/common.sh`
   (`ensure_app`, `deploy_image`, `storage_dir`).
3. Keep data under `storage_dir <name>` so nightly backups include it.
4. Add the settings it reads to `pop-in.conf.example` (all optional, with defaults) and a row to the
   modules table in the README.
5. If the app has an admin UI, `warn` that it's public until protected with Cloudflare Access.

## Testing

There's no test suite. Before opening a PR:

```bash
shellcheck -S warning cli/pop-in lib/*.sh install.sh */*.sh modules/*/module.sh
```

Then try it on a real box or a VM (Ubuntu 24.04 in Multipass or UTM is enough):

```bash
sudo ./install.sh          # twice: the second run must change nothing and still succeed
sudo pop-in add <module>
sudo pop-in doctor
sudo reboot                # then: sudo pop-in doctor is green again
```

CI runs shellcheck and a Python syntax check on every PR.

## Commits and pull requests

- Use [Conventional Commits](https://www.conventionalcommits.org): `feat: add vaultwarden module`,
  `fix(backup): keep env values with spaces`.
- One change per PR. Say what you tested and on which OS.
- Add a line under **Unreleased** in [CHANGELOG.md](CHANGELOG.md).

## Security issues

Don't open a public issue. See [SECURITY.md](SECURITY.md).
