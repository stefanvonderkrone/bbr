# 02: Balance the shards by measured time

Status: ready-for-human
Blocked by: none

## Problem

CI job `guard mutations (linux-x86_64, shard 7/8)` failed in PRs 89, 91 and 93 with "`zig build test-disclosure-toggle` did not end, because the run budget of 1700 s ran out". No test hung. The budget stopped `disclosure-toggle-pending-general-only`, the last slow entry of the shard, 70 to 100 s after its start.

The guard shard logs of 11 CI runs from December 15 to 20 hold 113 shard jobs. The speed of the runners differs. The baseline of `test-builtin-grammars` took 166 to 376 s. In 26 of the 113 shard jobs, the baselines took more than 1.85 times their fastest time. This document calls such a runner slow.

Shard 7/8 ran on a slow runner 4 times. It took 1644 s once and ran out of the budget 3 times. On the other runners it took 847 to 1490 s. Scaled to the same runner speed, it was the slowest shard.

The split by count caused it. `shard` took every 8th entry. Shard 7/8 got the most expensive mix:

- the baselines of 6 steps, the most of all shards, 670 build seconds on a fast runner,
- 3 `test-grammar-library-loader` entries of 160 to 200 s each,
- `m27-lazy-reuse`, 181 s.

The split also ran 42 baselines in total over the 8 shards, because each shard got entries of 4 to 6 steps.

## What to build

- Each `Mutation` holds `seconds`, its median time on a fast CI runner. `BASELINE_SECONDS` holds the median time of each baseline.
- `shard` gives each entry, the slowest first, to the shard with the fewest seconds after the entry. The seconds of a shard are its entries and the baselines of its steps. So an entry adds the baseline of its step only to a shard that does not run it yet.
- Each shard runs its baselines and its entries the slowest first, so its two builds end close together.
- CI keeps 8 shards, `--jobs 2`, `--budget 1700` and `timeout-minutes: 30`.

## How the seconds were measured

For each shard job, the speed of its runner is the mean ratio of its baseline times to the fastest time of the same baseline in all jobs. Each time is divided by that speed. `seconds` is the median of these times over at least 12 jobs per entry. A new entry takes the time of a similar entry of its step until CI measures it.

The first entry of a step in a slot takes about 60 s more than the next ones of the same step. `test-rehighlight` entries take 5 to 7 s after the first one. The split by time puts the entries of a step together, so fewer entries pay that cost.

## Check

- `tests/check_guard_mutations_test.py` proves that the slowest entry gets a shard of its own. With the split by count, the test fails.
- `tests/check_guard_mutations_test.py` reads the shard count, the jobs and the budget from `.github/workflows/ci.yml`. It fails when a shard needs more than the budget on a slow runner, at 2.3 times its `shard_seconds` divided by the jobs. With the split by count, it fails with `shard 7/8 needs about 1757 s on a slow runner`.
- `tests/check_guard_mutations_test.py` fails when a step has no `BASELINE_SECONDS`.
- `tests/check_guard_mutations_test.py` still proves that each entry lands in exactly one shard for 1 to 8 shards.

## Completion notes

### Why 2.3

On the 113 shard jobs, a shard took up to 2.29 times its `shard_seconds` divided by the jobs. The 3 jobs that ran out of the budget took at least 2.23 times.

### Model

A model runs each shard on 2 FIFO workers with the baselines first, from the median times. On the split by count, it matches the measured totals of 109 passing shard jobs with a median ratio of 0.99, from 0.88 to 1.22.

| Split | Slowest shard, model s | Sum of shards, model s | Baselines | Slowest shard × 2.3, estimate s |
|---|---|---|---|---|
| By count, 8 shards | 828 (shard 7) | 5816 | 42 | 1757 (shard 7) |
| By count, 9 shards | 737 | 6034 | 45 | not checked |
| By count, 10 shards | 796 | 6275 | 48 | not checked |
| By time, 8 shards | 613 | 4763 | 21 | 1289 |

More shards with the split by count do not help. The split by time cuts the slowest shard by 26 % and the sum by 18 %. On a slow runner, the slowest shard needs about 1289 s of the 1700 s budget.

### Why not a larger budget

A larger budget and `timeout-minutes` would let shard 7/8 pass on a slow runner, but the required check would then take more than 30 minutes. The imbalance would stay.

### CI must confirm

A human pushes the branch. The ticket is resolved when CI shows these points.

- Every shard passes. On a fast runner, each shard takes about 600 to 750 s. On a slow runner, each shard takes at most about 1300 to 1450 s.
- The log of each shard lists its baselines and entries the slowest first.
