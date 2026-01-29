# Cache Testbench

A self-checking SystemVerilog testbench for a 4-way set-associative cache. The focus of this repo is the testbench (`hvl/vcs/top_tb.sv`), which randomizes cache transactions, runs a behavioral “golden” cache model in parallel, drives the DUT, and compares the observed vs expected behavior (including miss traffic: allocate reads + dirty writebacks).

---

## Repo layout
```
.
├── hdl/
│ ├── cache.sv # DUT (cache)
├── hvl/
│ └── vcs/
│ └── top_tb.sv # Main testbench
└── testcode/
  └── memory.lst # Backing memory contents for golden model
```


---

## DUT quick context (what the testbench expects)

The DUT is a 4-way, 16-set cache with:
- **Line size:** 256b (32B) = 8 words × 32b
- **Index:** `addr[8:5]` (16 sets)
- **Word select:** `addr[4:2]` (0..7)
- **Tag:** `addr[31:9]`
- **Replacement:** Tree-PLRU (3 bits / set)
- **Write policy:** write-back + write-allocate
- **Per-way state:** tag, valid, dirty, data

### Ports (summary)
- **Upstream (CPU / UFP):**
  - `ufp_addr[31:0]`
  - `ufp_rmask[3:0]`, `ufp_wmask[3:0]` (byte enables for a 32b word)
  - `ufp_wdata[31:0]`
  - `ufp_rdata[31:0]`
  - `ufp_resp` (1 when operation completes)
- **Downstream (memory / DFP):**
  - `dfp_addr[31:0]` (32B aligned for line ops)
  - `dfp_read`, `dfp_write`
  - `dfp_rdata[255:0]`, `dfp_wdata[255:0]`
  - `dfp_resp` (memory handshake)

The cache internally latches a request until it can respond (via `cycle_latch_active` and latched UFP fields), and implements a simple FSM:
- `IDLE` → `HIT` → (hit: respond) or (miss: `WRITEBACK` if dirty else `ALLOCATE`) → `IDLE`

---

## Testbench: `hvl/vcs/top_tb.sv`

This is the main value of the repo.

### High-level flow

Each iteration:
1. **Generate a randomized transaction** (hit-biased sometimes, otherwise miss with valid backing memory)
2. **Golden model updates** its internal cache state and emits an expected `output_transaction_t`
3. **Drive the DUT** with the transaction and record what actually happened into another `output_transaction_t`
4. **Compare** golden vs DUT
5. If DUT wrote back, **update golden backing memory** to keep the models consistent

### Memory model hookup

The DUT’s DFP port connects to a simple line-based memory model:
- `mem_itf_wo_mask` + `simple_memory_256_wo_mask #(.DELAY(6))`
- The testbench also maintains a software “backing memory” map:
  - `bit [255:0] golden_mem [logic [31:5]];`
  - keyed by **line address** (`addr[31:5]`)

At startup, golden memory is initialized via:
- `testcode/memory.lst` (default)
- override with plusarg:
  - `+MEMLST_ECE411=<path/to/memory.lst>`

### Transaction structs

#### `input_transaction_t`
Defines one cache operation:
- `address` (byte address; word aligned in this TB)
- `transaction_type` (`0` read, `1` write)
- `rmask`, `wmask`, `wdata`
- decoded convenience fields:
  - `line_addr` = `{address[31:5], 5'b0}`
  - `set_index` = `address[8:5]`
  - `tag` = `address[31:9]`
  - `word_idx` = `address[4:2]`
- miss support:
  - `force_miss`
  - `dfp_rdata` (line to be returned by memory on allocate)

#### `output_transaction_t`
Records expected/observed behavior:
- classification:
  - `was_hit_initial`
  - `caused_writeback`
  - `caused_allocate`
- upstream expectations:
  - `expect_ufp_resp`
  - `returned_data`
  - `returned_byte_valid`
  - `resp_latency_min` (cycles until resp)
- downstream expectations:
  - `dfp_read_issued`, `dfp_write_issued`
  - `dfp_addr_read`, `dfp_addr_write`
  - `dfp_allocate_rdata`
  - `dfp_writeback_data`

### Random stimulus generation

`generate_input_transaction()`:
- Randomly chooses **hit vs miss**
- **Hit generation**:
  - Calls `get_cached_addresses()` which scans golden tag/valid arrays
  - Picks a cached line, random word index, and random read/write + masks/data
- **Miss generation**:
  - Chooses a set + tag **that does not match any valid way** in that set
  - Ensures the chosen line exists in `golden_mem`
  - Sets `inp.dfp_rdata` to the backing memory line so the golden model and memory model agree

### Golden cache model

`golden_cache_do(inp)`:
- Software model of:
  - hit detection across 4 ways
  - tree-PLRU victim choice
  - dirty writeback behavior
  - allocate fill behavior
  - read masking + write byte enables into the correct word within the line
  - PLRU update on access (`plru_after_access()`)

Important conventions:
- **Masked reads**: bytes not selected by `rmask` are returned as `0x00`
- **Writes**: only bytes enabled by `wmask` are updated; line becomes dirty

### Driving and observing the DUT

`drive_dut(inp, dut_out)`:
- Drives UFP request (addr + masks + wdata)
- Waits until `ufp_resp` goes high
- While waiting, observes DFP activity through the memory interface:
  - captures first allocate read addr (`dfp_itf.read[0]`)
  - captures first writeback addr+data (`dfp_itf.write[0]`)
  - captures allocated line data when memory responds on a read
- Records:
  - latency in cycles until `ufp_resp`
  - returned `ufp_rdata`
  - whether downstream traffic occurred (classifying hit vs miss)

### Checking

`compare_outputs(golden_out, dut_out)` checks:
- response must occur, and **not earlier** than golden minimum latency
- hit/miss classification matches
- allocate (DFP read) presence matches and address is **32B aligned**
- allocate read address matches and returned line matches expected
- writeback presence matches and address is **32B aligned**
- writeback address/data match expected
- returned data matches expected (masked by returned byte-valid)

If any mismatch occurs, the TB emits `$error(...)`.

### Main test loop

The `initial` block:
- initializes golden cache arrays (valid/dirty/tag/data/plru)
- resets the DUT
- runs `num_txn = 100` transactions:
  - generate → golden → drive → compare
  - updates `golden_mem` on DUT writeback (so future misses see the updated memory contents)
  - checks `dfp_itf.error` for protocol issues
- ends with `$finish`

---

## Running (VCS)

Typical VCS flow (adjust file lists to your repo):

```bash
vcs -full64 -sverilog \
  -timescale=1ps/1ps \
  -debug_access+all \
  -lca \
  -f filelist.f \
  -o simv

./simv +MEMLST_ECE411=testcode/memory.lst

