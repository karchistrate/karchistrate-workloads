# The lab: break Kafka on purpose

**This page is all you need to run an experiment.** Follow [the steps](#run-one-experiment), then use the experiment's
card. You don't need [DESIGN.md](DESIGN.md) (how the lab is built) or [README.md](README.md) (what it consists of).
[RUNS.md](RUNS.md) holds results and explanations of earlier runs: read it only after your own.

## Run one experiment

**A script does the experiment. You don't have to click anything.** Your job is to predict before it runs and to
explain afterwards. The console is there if you want to watch.

All commands run in `examples/11-kafka-markets`, with `kubectl` pointing at the kind cluster.

**Once, before your first experiment:** the lab is deployed (`./deploy.sh`). To watch, open
<https://kafka-lab.kind.karchistrate.dev> and sign in as `ex-11-kafka-markets-admin`:

```bash
kubectl -n ex-11-kafka-markets get secret console-users -o jsonpath='{.data.admin}' | base64 -d; echo
```

**Then, for each experiment** (with `G7` as the example):

1. **Pick** a [card](#experiments). Read its *What happens*.
2. **Predict.** Write an answer to each question under *Predict*, with a number where you can, and why.
   A wrong guess is fine. Don't open the script or an old results file yet: both contain a prediction.

   ```bash
   mkdir -p experiments/results && ${EDITOR:-nano} experiments/results/G7-prediction.md     # Git ignores it
   ```
3. **Run** the card's command and leave the terminal open. It prints each step as it goes and restores everything at
   the end.

   ```bash
   experiments/G7.sh
   ```
4. **Watch** (optional) the places the card names.
5. **Read the results.** The last lines of the run name the file.

   ```bash
   less "$(ls -t experiments/results/G7/*.md | head -1)"
   ```
   Read **Observations** first and compare it with your notes. Then read **Checks** and the script's **Prediction**.
6. **Explain.** At the bottom of that file, fill in **Explanation** (it has questions for you) and
   **Production takeaway**: what you would now do differently in production.
7. **Optional:** run it again with one of the card's options, after predicting what changes. `--help` shows a script's
   options with their defaults.

### Rules and problems

* **One experiment at a time.** They share the lab consumers and the live stream.
* `verify.sh` expects a fresh deploy: run it before the experiments, not after.
* A non-zero exit means a check didn't hold. That is a result too: read it before you run again.
* Ctrl-C is safe: the script restores what it changed.
* Scratch topics are deleted at the end unless you pass `--keep`. Kept ones count against a 64 MiB budget (a kept
  G7 run uses 28): delete them on the console's Topics page. Consumer groups stay until `teardown.sh`.

| The script says | Do this |
|---|---|
| `lab-consumer-N is running: stop it first` | Console → Lab → Lab consumers: **Stop**, then **↺ overrides** |
| `the bars stream runs: stop it first` | Console → Lab → Spark: bars stream: **Stop** |
| `creating … failed (the scratch budget?)` | Delete old `ex11.scratch.*` topics on the Topics page |
| `signing in … failed` | Check that the console opens; run `./deploy.sh` |

### Where to watch

| Card says | In the console | You see |
|---|---|---|
| Runs | **Lab** → Publish N events | how far the generator is |
| Consumers | **Lab** → Lab consumers | each consumer's state, partitions and lag |
| Timeline | **Lab** → Timeline, filtered by the group | joins, partition moves, the script's markers, duplicates and gaps |
| Group | **Groups** → the group | members and lag per partition |
| Messages | **Topics** → the topic → Messages | the records, with partition, offset, key and value |
| Lake, Spark, Reconcile, Brokers, Audit | the page or Lab panel of that name | |

Scratch topics are named `ex11.scratch.<id>-<time>…` and groups `ex11.lab-consumer.<id>-<time>…`, with the id in
lower case.

## Experiments

| Theme | Experiments |
|---|---|
| [Partitioning](#partitioning) | G7, G1, G2, G4 |
| [Consumer groups](#consumer-groups) | G6, G3, G5, G8 |
| [Backpressure](#backpressure) | B1, B7, B4, B2, B3, B6, B5 |
| [Delivery guarantees](#delivery-guarantees) | D6, D3, D4, D5 |
| [Replay](#replay) | R1, R3, R4, R2 |
| [State](#state) | S1, S2, S3, S4 |
| [Pipelines into a database](#pipelines-into-a-database) | A3 |
| [Administration, security, monitoring](#administration-security-monitoring) | A1, A2, O3 |
| [Broker failures](#broker-failures) (affect the shared cluster) | O4, O1, D1, D2, O2 |

Start with G7. In a card, **Needs** names what can make you wait:

* **a market day:** the script waits until the simulated day has enough time left (the night between two takes
  5 minutes; it gives up after 45). The times on the cards don't include this wait;
* **Spark:** it starts a Spark application (about 2.8 GiB).

## Partitioning

The book: chapters 3 and 4.

### G7: keys and order

**What happens:** 12,000 trades in 100 securities go into a 6-partition topic, keyed by `security_id`. A *security* is
one of the made-up stocks the generator trades; some trade much more often than others. Six consumers, one per
partition, copy the trades into a topic with **one** partition: its log is the order in which the group processed them.
Then the same again with **no key**.

**Predict**, for each of the two runs:
1. How many of the 100 securities have records on more than one partition?
2. How many of the 12,000 records are processed out of order for their security? (Each security's trades carry a
   rising `seq`.)
3. Why are the two runs the same, or different?

**Run** (about 2½ minutes): `experiments/G7.sh` — options `--count`, `--keep`

**Watch:** Runs, Consumers (`lab-consumer-0` to `-5` start, drain and stop, twice). The processing order is only
computed at the end.

**Results:** the table's *Securities on more than one partition* and *Processed out of order*.

**Look at the records** (optional, after `experiments/G7.sh --keep`): open **Messages** of the `-keyed` topic, set
*From* to offset 0 and *Filter* to `/security_id=<an id from any record>`, and compare the *Partition* column with the
`-null-keys` topic. In the `.out` topics the same filter shows the order of processing: follow `seq`. Delete the four
topics afterwards.

### G1: a hot key

**What happens:** three runs into 6-partition topics: normal keys, half of all events on one security, and
partitioning by sector. Six consumers then drain the hot-key topic.

**Predict:**
1. What share of the events does the fullest partition get in each run?
2. Draining the hot topic: when does the busiest consumer finish, compared with the others?
3. What would a seventh consumer change?

**Run** (about 2 minutes): `experiments/G1.sh` — options `--hot-share 0.5`, `--delay-ms`, `--count`, `--keep`

**Watch:** Consumers, Group (lag per partition).

**Results:** records per partition in each run, and the lag per partition with *Drained at*.

### G2: adding partitions while producing

**What happens:** a producer writes into 3 partitions. While it runs, the topic grows to 6. Six consumers then copy it
into a one-partition topic, as in G7.

**Predict:**
1. What happens to the records already written?
2. How many securities end up on two partitions?
3. Are records out of order within a partition? As processed by the group?

**Run** (about 2 minutes): `experiments/G2.sh` — options `--grow-at 12`, `--pace`, `--count`, `--keep`

**Watch:** Runs, the topic's partitions, Consumers.

**Results:** *In the topic, per partition* against *As processed*.

### G4: more consumers than partitions

**What happens:** eight consumers join one group on 6 partitions. Then one that is working stops.

**Predict:**
1. What do the two extra consumers do?
2. Who gets the stopped consumer's partition, and how fast?

**Run** (under a minute): `experiments/G4.sh` — options `--delay-ms`, `--count`, `--keep`

**Watch:** Consumers, Group (members), Timeline.

**Results:** members, partitions and idle members with 8 and with 7 consumers.

## Consumer groups

The book: chapter 4. **Kafka 4.3 is newer than it:** with KIP-848's `consumer` protocol the broker computes the
assignment, there is no group-wide barrier, and the session timeout is set on the broker.

### G6: one of two consumers goes away

**What happens:** two consumers share 100,000 events on 6 partitions. At t = 30 s something happens to
`lab-consumer-1`; at t = 60 s it is started again.

**Predict**, for the variant you run:
1. Which partitions move, and how many seconds after t = 30?
2. How many records are processed twice? Skipped?

**Run** (2–4 minutes): `experiments/G6.sh` — stops the consumer. Then, one at a time:

| Option | What happens to `lab-consumer-1` |
|---|---|
| `--variant crash` | dies without leaving the group |
| `--variant pause` | stops reading, stays in the group |
| `--variant static` | a static member crashes and comes back in time |
| `--variant static --protocol consumer` | the same under KIP-848 |

**Watch:** Consumers, Timeline. To do it by hand instead: Lab → Lab consumers → *Run G6 from here*.

**Results:** the reassignments, the lag per partition (every 2 s), duplicates and gaps.

### G3: a third consumer joins

**What happens:** two consumers run, a third joins, then it leaves. Three times: the eager `range` assignor,
`cooperative-sticky`, and KIP-848.

**Predict**, for each of the three:
1. On the join, how many of the 6 partitions do the first two have to give up?
2. On the leave, how many are revoked from the two that stay?
3. How long is a partition without an owner?

**Run** (about 3 minutes): `experiments/G3.sh` — options `--delay-ms`, `--phase`, `--count`, `--keep`

**Watch:** Consumers, Timeline.

**Results:** revoked partitions and *Longest without an owner* per protocol.

### G5: a pod restarts

**What happens:** two consumers share a backlog; the pod of `lab-consumer-1` is killed and comes back within
`session.timeout.ms` (30 s). Once with static membership (`group.instance.id` = the pod's name), once without.

**Predict**, for each:
1. How many rebalances does `lab-consumer-0` see?
2. After how many seconds does `lab-consumer-1` process again?

**Run** (about 2 minutes): `experiments/G5.sh` — options `--session-timeout-ms`, `--delay-ms`, `--count`, `--keep`

**Watch:** Consumers, Timeline.

**Results:** *Rebalances lab-consumer-0 saw* and *processes again after*.

### G8: a consumer loses its network

**What happens:** `lab-consumer-1` is cut off the network for 40 s but keeps running. Then the network returns.

**Predict:**
1. What does it do while cut off? When does the group give its partitions away?
2. How many records are processed twice? Skipped?
3. How does it find out?

**Run** (about 3 minutes): `experiments/G8.sh` — options `--isolated-s`, `--session-timeout-ms`, `--delay-ms`,
`--count`, `--keep`

**Watch:** Consumers, Timeline.

**Results:** the lag per partition and owners; the checks give the takeover time, duplicates and gaps.

## Backpressure

The book: chapters 3, 4 and 14. **Since the book:** Kafka 4.0 changed the Java producer's default `linger.ms` from 0
to 5. librdkafka has no `max.poll.records`: the lab consumer implements it itself.

### B1: a burst

**What happens:** one consumer that handles about 500 records/s reads a topic fed with 100/s. For 30 s another 900/s
arrive.

**Predict:**
1. How fast does the lag grow during the burst, in records/s?
2. How long after the burst until the lag is gone?

**Run** (about 4 minutes): `experiments/B1.sh` — options `--burst`, `--burst-s`, `--steady`, `--delay-ms`, `--keep`

**Watch:** Group (lag), Consumers.

**Results:** the total lag curve and the lag per partition; the checks give growth and drain rates.

### B7: processing takes longer than `max.poll.interval.ms`

**What happens:** two consumers take 500 records of 20 ms per poll, with `max.poll.interval.ms` = 6 s. After 60 s the
only change is 100 records per poll.

**Predict:**
1. What happens to a member 6 s into its batch? To its commit?
2. Of 4,000 records, how many are committed in the first minute?
3. What does the change to 100 do?

**Run** (about 3 minutes): `experiments/B7.sh` — options `--loop-s`, `--count`, `--keep`

**Watch:** Consumers, Timeline.

**Results:** records processed against records in the topic, evictions before and after, refused commits.

### B4: a slow destination

**Needs:** a market day.

**What happens:** `lake-sink`, which writes the live trades to the lake, gets 5 s slower per upload, for 90 s. Its
upload queue holds two batches.

**Predict:**
1. Where does the backlog build up: in the sink's memory or in Kafka?
2. Does the sink stay in its group?

**Run** (about 5 minutes): `experiments/B4.sh` — option `--slow-s`

**Watch:** Lab → Consumer: lake-sink, Group `ex11.lake-sink`, Lake.

**Results:** lag, backpressure and members *before / paused / slow / after*.

### B2: a producer over its quota

**What happens:** the same 60,000 events twice, without and with a byte-rate quota on the generator's user. The live
stream is stopped meanwhile.

**Predict:**
1. Which error does the producer get?
2. How much longer does the run take, and where do the records wait?

**Run** (about 1 minute): `experiments/B2.sh` — options `--bytes-per-s`, `--count`, `--keep`

**Watch:** Runs, ACLs → Quotas.

**Results:** *Seconds*, *Delivered*, *Longest throttle*, *Mean wait in the producer*.

### B3: the producer's buffer is full

**What happens:** under B2's quota, a producer with a 512 KiB buffer writes faster than the broker accepts. Once it
waits for room, once it drops what doesn't fit. The live stream is stopped meanwhile.

**Predict**, for each:
1. How many of the 40,000 records arrive?
2. How long does the run take, compared with the 10 s the source needs?

**Run** (about 1–2 minutes): `experiments/B3.sh` — options `--buffer-kb`, `--pace`, `--bytes-per-s`, `--count`, `--keep`

**Watch:** Runs.

**Results:** *Delivered*, *Dropped*, *QUEUE_FULL*, *Blocked*.

### B6: `linger.ms`

**What happens:** 6,000 events at 100/s into 6 partitions, with `linger.ms` 0 and 1000.

**Predict**, for each:
1. Records per batch?
2. Bytes per event, sent and on disk?
3. How long does a record wait in the producer?

**Run** (about 4 minutes, one of them waiting for metrics): `experiments/B6.sh` — options `--linger-ms`, `--pace`,
`--count`, `--keep`

**Watch:** Runs.

**Results:** records per batch, bytes per event, waits.

### B5: Spark starts with a backlog

**Needs:** Spark, a market day.

**What happens:** the bars stream reads the topic from the start, first with `maxOffsetsPerTrigger` 500, then with
1,000,000.

**Predict**, for each:
1. How large is the first micro-batch?
2. How long does a batch take, compared with the 5 s trigger?

**Run** (about 2 minutes): `experiments/B5.sh` — option `--limit`

**Watch:** Spark: bars stream.

**Results:** *Largest micro-batch* and the longest batch after the first.

## Delivery guarantees

The book: chapters 4, 7, 8 and 9. **Unlike Java,** librdkafka's `enable.idempotence` is off by default. The
cluster-wide `IdempotentWrite` ACL is gone. D1 and D2 are under [Broker failures](#broker-failures).

### D6: a consumer dies in the middle of a batch

**What happens:** one consumer crashes after 2,750 of 6,000 events and restarts. Three times: it commits **before**
processing, **after** processing, and in a producer **transaction** together with its output.

**Predict**, for each of the three:
1. How many records are never processed?
2. How many are processed twice?
3. In the transactional case, what does a `read_committed` reader of the output see?

**Run** (about 2 minutes): `experiments/D6.sh` — options `--crash-after`, `--count`, `--keep`

**Watch:** Consumers, Timeline.

**Results:** *Processed*, *Distinct*, *Twice*, *Never* per commit strategy.

### D3: aborted and open transactions

**What happens:** a job copies 10,000 records in transactions of 500 and aborts every 4th. Then it holds one
transaction open while another producer writes behind it.

**Predict:**
1. How many records do `read_committed` and `read_uncommitted` readers see?
2. While the transaction is open, can a `read_committed` reader see the other producer's records?

**Run** (under a minute): `experiments/D3.sh` — options `--abort-every`, `--hold-s`, `--batch`, `--count`, `--keep`

**Watch:** Messages of the `-out` topic with each *Isolation* (needs `--keep` to look afterwards).

**Results:** both readers' counts, last stable offset and high watermark, while open and after the commit.

### D4: a producer is killed

**Needs:** a market day.

**What happens:** the live generator's pod is killed 3 times while producing transactionally, then 3 times with only
an idempotent producer.

**Predict**, for each mode:
1. Missing records?
2. Duplicates?

**Run** (about 2 minutes): `experiments/D4.sh` — option `--kills`

**Watch:** Lab → Status strip and Consumer: market-auditor.

**Results:** *Records audited*, *Missing*, *Duplicates* per mode.

### D5: a sink is killed mid-batch

**Needs:** a market day.

**What happens:** `lake-sink` is killed with batches open. Then a second sink replays two minutes of trades twice, once
cutting its files by record time, once by wall clock.

**Predict:**
1. After the restart, does the lake have gaps or overlaps?
2. For each way of cutting: what does the second replay add to the first?

**Run** (about 10 minutes): `experiments/D5.sh`

**Watch:** Lake (coverage, objects).

**Results:** objects after pass 1 and 2 and overlapping batches, per rotation.

## Replay

The book: chapters 4, 6, 8, 12 and 14.

### R1: rebuild a stretch from a timestamp

**Needs:** Spark, a market day (and several minutes of waiting by design).

**What happens:** next to the running system, a second sink replays the last 4 minutes into another folder, and the
bars stream starts at the same time with a new checkpoint.

**Predict:**
1. Are the replayed files identical to the live sink's?
2. Do Spark's bars match the batch job's?

**Run** (about 10 minutes): `experiments/R1.sh` — options `--minutes`, `--spark off`

**Watch:** Lake, Spark: bars stream, Reconcile.

**Results:** objects in the window, only in one side, differing; bars compared and equal.

### R3: the same seed again

**What happens:** 20,000 events with seed 42 into 6 partitions, again with seed 42 at another speed into 3, then with
seed 43. The content of each topic is hashed.

**Predict:**
1. Which of the three hashes are equal?
2. What differs between two runs with the same seed?

**Run** (about 1 minute): `experiments/R3.sh` — options `--count`, `--keep`

**Watch:** Runs.

**Results:** *Records*, *Securities*, *Content hash* per run.

### R4: the committed offset is gone

**What happens:** a consumer stops about a quarter of the way through. Records are deleted up to the middle. It starts
again with `auto.offset.reset=earliest`.

**Predict:**
1. Does it get an error? Where does it continue?
2. What happens to the records in between, and does the lag show it?

**Run** (about 1 minute): `experiments/R4.sh` — options `--count`, `--keep`

**Watch:** Consumers, Timeline.

**Results:** *Committed*, *Log start after the delete*, *First record read again*.

### R2: a stream loses its checkpoint

**Needs:** Spark, a market day.

**What happens:** the bars stream is stopped for 60 s and started: with its checkpoint, then without it from `latest`,
then without it from `earliest`.

**Predict**, for each restart:
1. Are bars written twice?
2. Are minutes missing?

**Run** (about 7 minutes): `experiments/R2.sh` — option `--down-s`. It leaves duplicate bars in `bars_1m` on
purpose. They don't disturb the other experiments: those compare with the table as it was before, or look only at their
own stream's bars.

**Watch:** Spark: bars stream → *Check the Iceberg table*.

**Results:** *Bars*, *Of them twice*, *Minutes without a bar* per restart.

## State

The book: chapters 6 and 14. Its ch. 14 computes stock-market statistics with Kafka Streams; the bars stream here is
the Spark version, with the same windows and late-event problem.

### S1: late events

**Needs:** Spark, a market day.

**What happens:** 10% of the events arrive up to 600 simulated seconds late; the stream's watermark is 120. A batch job
then recomputes the day from the lake.

**Predict:**
1. Do the late trades reach the stream's bars? Is there an error or a log line?
2. How does the difference between batch and stream compare with Spark's `numRowsDroppedByWatermark`?

**Run** (about 5 minutes): `experiments/S1.sh` — options `--late-pct`, `--late-max-s`

**Watch:** Spark: bars stream, Reconcile.

**Results:** bars compared, equal, explained, unexplained; trades missing against rows dropped.

### S2: the size of the state

**Needs:** Spark, a market day.

**What happens:** the bars stream runs with a watermark of 60 and then 1,200 simulated seconds.

**Predict:**
1. How much more state does the longer watermark keep?
2. Does the state keep growing while the stream runs?

**Run** (about 10 minutes): `experiments/S2.sh` — options `--short-s`, `--long-s`

**Watch:** Spark: bars stream (state size).

**Results:** *Rows of state*, *Memory*, the last minute's samples.

### S3: the Spark driver is killed

**Needs:** Spark, a market day.

**What happens:** the driver pod of the running bars stream is killed; the operator starts another.

**Predict:**
1. Are any bars written twice?
2. Are minutes missing?

**Run** (about 3 minutes): `experiments/S3.sh`

**Watch:** Spark: bars stream.

**Results:** *Bars*, *Twice*, *Minutes without a bar*, before and after the kill.

### S4: a compacted topic

**What happens:** 50 versions of 20 keys and 5 tombstones go into a compacted topic with 5-second segments, then 3 more
versions of one key. The script watches the log cleaner.

**Predict:**
1. How many records are left after compaction?
2. When do the tombstones disappear?

**Run** (1 minute, up to 7 if the log cleaner is slow): `experiments/S4.sh` — options `--segment-ms`, `--within`,
`--keep`

**Watch:** Messages of the topic (needs `--keep` to look afterwards).

**Results:** *Records in the log*, *Live keys*, *Superseded*, *Tombstones*, as written and after each pass.

## Pipelines into a database

The book: chapters 8 and 9.

### A3: three ways into ClickHouse, under crashes

**Needs:** ClickHouse and Kafka Connect (`EX11_CONNECT=1 ./deploy.sh`), a market day with 15 minutes left.

**What happens:** `ch-sink` (our consumer), Kafka Connect (claims exactly once) and `lake-sink` are killed with work in
flight, Connect also inside an INSERT and on a topic that has just gone quiet. A second connector without
`exactlyOnce` is the control: its duplicates show that there was something to repeat.

**Predict**, for each path:
1. Duplicates or missing rows after a crash?
2. Does the answer change on a quiet topic?

**Run:** `experiments/A3.sh` — option `--tries`. With `EX11_DISRUPTIVE=1` it also tests ClickHouse's own Kafka engine,
by cutting one **shared** ClickHouse server off from the brokers for a minute: every application's Kafka tables on it
wait. ClickHouse itself isn't restarted. At the end the script removes the rows it made appear twice.

**Watch:** ClickHouse page (*Against the auditor*, Kafka Connect).

**Results:** duplicates / missing per path and crash.

## Administration, security, monitoring

The book: chapters 5, 11 and 13. There is no ZooKeeper (ch. 6, 12): the brokers are their own KRaft quorum.

### A1: what a click in the console does

**What happens:** every admin action on a scratch topic, then an attempt to delete a topic managed by Git.

**Predict:**
1. Whose permissions does the broker check: yours or the console's?
2. Who can tell afterwards what you did?

**Run** (under a minute): `experiments/A1.sh`

**Watch:** Audit.

**Results:** *Console action*, *Admin API call*, *ACL on the topic*, *Audited as*.

### A2: who is refused, and expiring tokens

**Needs:** Keycloak admin rights.

**What happens:** three clients try what they may not. Then a producer writes for 200 s with tokens that live 60 s.

**Predict:**
1. Which error does each get: wrong topic, read-only identity, no valid token?
2. What happens to an open connection when its token expires?

**Run** (about 4 minutes): `experiments/A2.sh` — options `--ttl-s`, `--for-s`

**Watch:** terminal.

**Results:** token lifetime, records acknowledged, connections closed, client errors.

### O3: three ways to measure lag

**Needs:** a market day.

**What happens:** a consumer runs at half the producer's speed, then is paused. Its lag is read from the Admin API, from
Kafka Exporter, and as the age of the next record.

**Predict:**
1. Do the three agree while it is falling behind? While it is paused?
2. Does a healthy consumer have zero lag?

**Run** (about 1–2 minutes): `experiments/O3.sh` — options `--pace`, `--delay-ms`, `--for-s`, `--keep`

**Watch:** Group (lag).

**Results:** each source *While it fell behind* and *Paused*.

## Broker failures

> **These stop brokers of the shared cluster.** Every topic and consumer on it is affected. Make sure nobody else needs
> Kafka. They run only with `EX11_DISRUPTIVE=1` and need cluster-admin rights.

Each script restores the cluster when it exits, and a watchdog does it if the script is killed. To check or repair:

```bash
experiments/restore-brokers.sh --check    # only check
experiments/restore-brokers.sh            # repair, then check
```

The book: chapters 6, 7 and 12. **Without ZooKeeper** the controllers are the brokers' own Raft quorum, and KRaft
notices a dead broker by its missing heartbeats (`broker.session.timeout.ms`, 9 s).

### O4: a partition's leader goes away

**What happens:** the leader of a partition gets SIGTERM; in a second round, SIGKILL. A producer with retries and one
without write meanwhile, and a consumer reads.

**Predict**, for each:
1. For how long can't anyone write to the partitions it led? To the others? With `acks=1` and `acks=all`?
2. Does the producer with retries lose or duplicate anything?

**Run** (2–4 minutes): `EX11_DISRUPTIVE=1 experiments/O4.sh` — options `--pace`, `--for-s`, `--keep`

**Watch:** Brokers, Timeline.

**Results:** new leader after, seconds of failed writes per partition, consumer pause, missing and duplicates.

### O1: a broker is down for maintenance

**What happens:** one broker is stopped and kept down for 45 s while a producer writes with `acks=all`.

**Predict:**
1. How many under-replicated partitions do the other two report? Do writes fail?
2. When the broker is back, what does it lead?

**Run** (2–4 minutes): `EX11_DISRUPTIVE=1 experiments/O1.sh` — options `--down-s`, `--pace`, `--keep`

**Watch:** Brokers.

**Results:** leaders and under-replicated partitions per broker, before, down and back.

### D1: `acks` against a dying leader

**What happens:** a leader loses its followers for 15 s, keeps taking writes, and crashes. Three producers write the
same events with `acks=0`, `1` and `all`.

**Predict**, for each producer:
1. How many records is it told were written?
2. How many are lost?

**Run** (2–4 minutes): `EX11_DISRUPTIVE=1 experiments/D1.sh` — options `--cut-s`, `--pace`, `--for-s`, `--keep`

**Watch:** Brokers.

**Results:** *Told “written”*, *In the topic*, *Lost*, *Twice*, longest wait.

### D2: two brokers down

**What happens:** `min.insync.replicas=2`. One broker is stopped, then a second one. Writes with `acks=1` and
`acks=all` are tried throughout; for about half a minute no metadata can change.

**Predict:**
1. With one down: which writes fail?
2. With two down: which fail, and with what error?
3. Is anything acknowledged lost?

**Run** (2–4 minutes): `EX11_DISRUPTIVE=1 experiments/D2.sh`, then `--second cut` (the second broker loses its network
instead of stopping). Other options `--down-s`, `--keep`.

**Watch:** Brokers.

**Results:** how long writes failed, per phase, `acks` and partition, and the error.

### O2: leadership after a restart

**Needs:** the platform repo next to this one (`scripts/kafka/`).

**What happens:** a broker restarts, then a preferred-leader election runs. Then a busy and an idle topic are given
unbalanced leaders and Cruise Control rebalances them.

**Predict:**
1. What does the restarted broker lead, before and after the election?
2. If every broker leads the same number of partitions, is the load even? What can an election fix?

**Run** (10–15 minutes, rolls all brokers twice): `EX11_DISRUPTIVE=1 experiments/O2.sh` — options `--pace`, `--keep`

**Watch:** Brokers, Platform.

**Results:** leaders per broker at each stage, and each broker's share of the records.

## Several at once

For unattended runs, when you don't want to predict each one:

```bash
experiments/run-all.sh groups D6 S4                 # themes and single ids; --help lists the themes
experiments/run-all.sh                              # everything except brokers and pipelines
EX11_DISRUPTIVE=1 experiments/run-all.sh brokers    # stops shared brokers
```
