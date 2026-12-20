#!/bin/bash
# Backs up HipShot's chats, API keys and settings, then removes every trace of it.
# Same as ./scripts/uninstall.sh --backup; options (--dry-run, --yes) pass through.
# Put the backup back with ./scripts/restore.sh.
exec "$(dirname "$0")/uninstall.sh" --backup "$@"
