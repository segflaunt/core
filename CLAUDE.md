# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## CLOD Integration

**CLOD Registered**: Yes - project 'core'

```bash
# Session management
~/CLOD/clod.sh resume core              # Start session
~/CLOD/clod.sh set-state core "status" "situation" "blockers" "next"

# Memory capture
~/CLOD/clod.sh decide core "decision" "rationale" "alternatives" "context"
```

See STATE.md for current project state.

## Project Notes

- When asked about libp2p, check if a rust-libp2p folder exists which contains the cloned rust libp2p codebase. Read through to figure out what the best response it. If its a question about best practice when implementing protocols read @rust-libp2p/protocols/ specifically.
