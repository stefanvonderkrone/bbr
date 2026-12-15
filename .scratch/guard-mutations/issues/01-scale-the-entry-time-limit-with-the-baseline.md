# 01: Scale the entry time limit with the baseline

Status: resolved
Blocked by: none

## Problem

PR 85 CI run 49524998152, shard 4/8, failed with `TIMEOUT m27-lazy-init (600.1s)`. No test hung. The runner was slow. The baseline of `test-builtin-grammars` took 341.9 s on that runner. On the other runs of the last days, the same baseline took 149 to 328 s.

`m27-lazy-init` prepares every BuiltInGrammar in `TreeSitterHighlighter.init`, so it takes about 2 times the baseline of its step. On a runner that is about 2 times slower, a normal run of the entry passes the fixed entry limit of 600 s. PR 82 set that limit so that a hung entry shows as `TIMEOUT <id>` before the 30-minute job limit.

## What to build

- The time limit of an entry follows the measured baseline of its step in the same run: `max(ENTRY_TIMEOUT, ENTRY_FACTOR × baseline)`, with `ENTRY_TIMEOUT = 600` and `ENTRY_FACTOR = 3`. A step whose baseline did not pass gives its entries 600 s.
- The baselines run before the entries, so each entry knows its baseline when it starts.
- `--budget SECONDS` ends every build that much time after the start of the tool. CI passes `--budget 1700`. A build that the budget stops, or never starts, shows as `TIMEOUT <id>` with the reason "the run budget of 1700 s ran out". The run then fails.
- A hang still shows as `TIMEOUT <id>` and fails the run.

## Check

- `tests/check_guard_mutations_test.py` replays run 49524998152 on a fake clock. It fails before the change and passes after it.
- `tests/check_guard_mutations_test.py` also proves that a hang which meets the budget names every entry that did not end.
- The guard shard logs of the last 10 CI runs show that the new limit covers every measured normal entry with margin.

## Completion notes

### Why k = 3

The guard shard logs of the 10 CI runs from 49388268822 to 49526240100 hold 633 entry results. `m27-lazy-init` takes up to 2.14 times the baseline of its step. Every other entry takes at most 1.18 times its baseline. A factor of 3 gives `m27-lazy-init` 40 % more time than its slowest measured ratio. On the slow runner of run 49524998152, the limit becomes 3 × 341.9 = 1026 s. The expected time of the entry there is about 2.14 × 341.9 = 732 s.

| Step | Entries | Baseline s | Slowest entry s | Max entry / baseline | New limit s | Least headroom | Max entry / new limit |
|---|---|---|---|---|---|---|---|
| test-builtin-grammars | 140 | 149 to 342 | 600 (the TIMEOUT) | 2.14 (m27-lazy-init) | 600 to 1026 | 212 s (m27-lazy-init 444 of 656) | 0.68 |
| test-comment-overview | 9 | 103 to 208 | 66 | 0.56 | 600 to 623 | 534 s | 0.11 |
| test-disclosure-toggle | 4 | 110 to 202 | 87 | 0.60 | 600 to 605 | 513 s | 0.14 |
| test-grammar-library-loader | 210 | 243 to 537 | 417 | 1.01 | 730 to 1610 | 507 s | 0.34 |
| test-grammar-library-pack | 20 | 15 to 24 | 29 | 1.18 | 600 | 571 s | 0.05 |
| test-rehighlight | 190 | 62 to 135 | 130 | 1.11 | 600 | 470 s | 0.22 |
| test-terminal-text | 60 | 74 to 156 | 116 | 1.16 | 600 | 484 s | 0.19 |

`m27-lazy-init` in each of the 10 runs:

| Run | Baseline s | Entry s | Entry / baseline | Old limit s | New limit s |
|---|---|---|---|---|---|
| 49526240100 | 182.5 | 271.9 | 1.49 | 600 | 600 |
| 49524998152 | 341.9 | 600.1, TIMEOUT | at least 1.76 | 600 | 1026 |
| 49518539761 | 193.9 | 336.1 | 1.73 | 600 | 600 |
| 49507848328 | 161.9 | 276.2 | 1.71 | 600 | 600 |
| 49475198241 | 174.7 | 340.1 | 1.95 | 600 | 600 |
| 49428747456 | 218.6 | 443.6 | 2.03 | 600 | 656 |
| 49407653974 | 163.8 | 334.3 | 2.04 | 600 | 600 |
| 49403966159 | 176.8 | 354.8 | 2.01 | 600 | 600 |
| 49403305634 | 163.1 | 348.5 | 2.14 | 600 | 600 |
| 49388268822 | 174.3 | 354.6 | 2.03 | 600 | 600 |

### Why a budget

A model of each shard on 2 FIFO workers matches the measured `total` of 87 shard logs from the last 11 runs within 1.1 s. It shows that a per-entry limit alone cannot name every hang before the job limit:

- With the old fixed 600 s, a hang in the worst place makes shard 4/8 of run 49524998152 take 1971 s. The job limit is 1800 s.
- With `max(600, 3 × baseline)`, a hang in a loader entry gets up to 1610 s. Shard 1/8 of run 49526240100 then takes 2660 s.

The budget ends every build 1700 s after the start of the tool. The setup steps of a shard job take 10 to 21 s. So the tool reports a hang before the job limit of 30 minutes in every place.

### Cost

- The entries wait for all baselines of the shard. In the model, this adds 0 to 92 s to a shard, 27.5 s on average. The slowest shard of the 10 runs grows from 1417 s to 1429 s.
- With no hang, the limits add no time.

### Slow runner

The entries and their baselines slow down together, so the ratio stays below 3 and no normal entry times out. A shard that needs more than 1700 s in total still fails. The budget then names each entry that did not end, instead of a job that GitHub stops without a name. At 2 times the speed of a normal runner, the slowest shards of these 10 runs need about 2700 s, so they fail that way.

### Verification

- The slow-runner test lists the entry before its baseline. With the entries and baselines in one phase, it prints `TIMEOUT   slow-entry (600.0s)`, so it proves the phase split.
- Before the change, the new test printed `TIMEOUT   slow-entry (600.0s)`. After it, the test prints `caught    slow-entry (730.0s)`.
- `python3 tools/check_guard_mutations.py --only m33-pack-pin-check --jobs 1 --budget 5` reports both the baseline and the entry as TIMEOUT with the budget reason, and exits 1.
- `python3 tools/check_guard_mutations.py --only m33-pack-pin-check --jobs 1 --budget 1700` reports `passes` and `caught`, and exits 0.
