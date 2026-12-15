# Contributing

FameClaw is mostly MIT. Two files are under **FSL-1.1-MIT** (see `LICENSE-FSL`):

- `scripts/score_channels.py`
- `scripts/negotiate.py`

The owner welcomes PRs that improve those files for FameClaw itself; do not use them to build a competing hosted product.

## Dev checks

```bash
make test
bash -n scripts/*.sh
python3 -m py_compile scripts/*.py
```

Never commit API keys, app passwords, or live outreach credentials. Do not run `outreach.py` with `--confirm` in CI — set `FAMECLAW_NO_SEND=1`.
