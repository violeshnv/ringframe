# RingFrame

A minimal event-driven async framework built directly on io_uring, exposing explicit frames, lifetimes, and continuations instead of coroutines.

This project is a small experimental async framework built directly on Linux io_uring.

It exposes async execution as an explicit event-driven state machine.
IO lifetimes and user state lifetimes are modeled separately, with reference-counted transactions spanning multiple kernel events.

The goal is not to hide async complexity, but to make it explicit, predictable, and debuggable.

This repository is a work in progress. TODO comments document design questions and future improvements, and are kept intentionally.

```bash
git clone https://github.com/violeshnv/ringframe.git
cd ringframe
zig build run
```

More information can be found in source codes' comments.
