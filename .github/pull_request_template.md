## What and why

Fixes #

## What was tested

- Mac and macOS:
- Adapter and link (USB 3.0 direct, hub or dock, USB 2.0):
- Monitor:
- `make check`: pass / fail
- Hardware checks run (`TESTING.md` H numbers), and the result:
- If the change touches the USB path, buffering, the watchdog or frame timing: A/B numbers (`TESTING.md` section 6):

## Checklist

- [ ] No `getenv("FL_...")` test switches in `engine.m` or `cli.m`
- [ ] No vendor driver files, disassembly, decompiler output or USB captures, and no hostnames or personal details in the text
- [ ] New behaviour has a check in `TESTING.md` or a software test
- [ ] I say below if an AI assistant helped
