module top_tb;
    timeunit 1ps;
    timeprecision 1ps;
    //---------------------------------------------------------------------------------
    // Waveform generation.
    //---------------------------------------------------------------------------------
    initial begin
        $fsdbDumpfile("dump.fsdb");
        if ($test$plusargs("NO_DUMP_ALL_ECE411")) begin
            $fsdbDumpvars(0, dut, "+all");
            $fsdbDumpoff();
        end else begin
            $fsdbDumpvars(0, top_tb, "+all");
        end
    end

    localparam bit VERBOSE = 1;

    logic clk, rst;

    logic [31:0]  ufp_addr;
    logic [3:0]   ufp_rmask, ufp_wmask;
    logic [31:0]  ufp_rdata, ufp_wdata;
    logic         ufp_resp;

    logic [31:0]  dfp_addr;
    logic         dfp_read, dfp_write;
    logic [255:0] dfp_rdata, dfp_wdata;
    logic         dfp_resp;

    cache dut (
    .clk       (clk),
    .rst       (rst),

    .ufp_addr  (ufp_addr),
    .ufp_rmask (ufp_rmask),
    .ufp_wmask (ufp_wmask),
    .ufp_rdata (ufp_rdata),
    .ufp_wdata (ufp_wdata),
    .ufp_resp  (ufp_resp),

    .dfp_addr  (dfp_addr),
    .dfp_read  (dfp_read),
    .dfp_write (dfp_write),
    .dfp_rdata (dfp_rdata),
    .dfp_wdata (dfp_wdata),
    .dfp_resp  (dfp_resp)
    );

    mem_itf_wo_mask #(.CHANNELS(1), .DWIDTH(256)) dfp_itf (.clk(clk), .rst(rst));
    simple_memory_256_wo_mask #(.DELAY(6)) memory_model (.itf(dfp_itf));
    assign dfp_itf.addr [0] = dfp_addr;
    assign dfp_itf.read [0] = dfp_read;
    assign dfp_itf.write[0] = dfp_write;
    assign dfp_itf.wdata[0] = dfp_wdata;
    assign dfp_rdata = dfp_itf.rdata[0];
    assign dfp_resp  = dfp_itf.resp [0];

    initial clk = 1'b0;
    always  #1 clk = ~clk;  // 100 MHz clock (10 ns period)

    typedef struct packed {
        logic [31:0] address; // Address to read from.
        bit transaction_type; // Read or write? You could make an enum for this.
        // ... what else defines an input transaction? Think: rmask/wmask, data...
        logic [3:0]  rmask;
        logic [3:0]  wmask;
        logic [31:0] wdata;

        logic [31:0] line_addr;     // address with [4:0]=0 (256-bit aligned)
        logic [3:0]  set_index;     // address[8:5] for 16 sets
        logic [22:0] tag;           // address[31:9]
        logic [2:0]  word_idx;      // address[4:2] selects 1 of 8 words in the line

        // Note that it's useful to include the DFP signals here as well for
        // planned misses, like this:
        bit force_miss; 
        bit [255:0] dfp_rdata; // Maybe more here?
        // What else?
    } input_transaction_t;

    // The output transaction tells us how the cache is expected to behave due
    // to an input transaction.
    typedef struct packed {
        // high level
        bit was_hit_initial;
        bit caused_writeback;
        bit caused_allocate;

        // Upstream expectations
        bit expect_ufp_resp;
        bit [31:0] returned_data;
        logic [3:0] returned_byte_valid;
        logic [7:0]  resp_latency_min; 

        // Downstream expectations
        bit dfp_read_issued;
        bit dfp_write_issued; 
        logic [31:0] dfp_addr_read; 
        logic [31:0] dfp_addr_write;
        bit [255:0] dfp_allocate_rdata;
        bit [255:0] dfp_writeback_data; 

        // what else do you need?
    } output_transaction_t;

    // Similarly, make arrays for tags, valid, dirty, plru.
    localparam int SETS      = 16;
    localparam int WAYS      = 4;
    localparam int LINE_BITS = 256; // 32 bytes
    localparam int TAG_BITS  = 23;  // 32 - 4(index) - 5(offset)
    localparam int PLRU_BITS = 3;   // Tree-PLRU for 4-way

    logic [LINE_BITS-1:0] golden_data [SETS][WAYS];
    logic [TAG_BITS-1:0] golden_tag [SETS][WAYS];
    logic golden_valid [SETS][WAYS];
    logic golden_dirty [SETS][WAYS];

    logic [PLRU_BITS-1:0] golden_plru  [SETS];

    bit [LINE_BITS-1:0] golden_mem [logic [31:5]];

    string tb_memfile = "testcode/memory.lst";  // default if no plusarg is given
    initial begin
    string tmp;
    if ($value$plusargs("MEMLST_ECE411=%s", tmp)) tb_memfile = tmp;
    $display("TB: loading golden_mem from %s", tb_memfile);
    $readmemh(tb_memfile, golden_mem);
    end

    function automatic void get_cached_addresses(output logic [31:0] addrs[$]);
        addrs.delete();
        for(int set = 0; set < SETS; set++) begin
            for(int way = 0; way < WAYS; way++) begin
                if (golden_valid[set][way]) begin
                    logic [31:0] line_addr = {golden_tag[set][way], set[3:0], 5'b0};
                    addrs.push_back(line_addr);
                end
            end
        end
    endfunction

    function input_transaction_t generate_input_transaction();
        // This function generates an input transaction. 

        input_transaction_t inp;
        bit do_hit;
        logic [3:0] set_idx;
        logic [22:0] tag_candidate;
        bit tag_conflicts, have_mem;
        logic [31:0] la_try;
        logic [2:0] word_idx;
        logic [31:0] la;

        bit          tr;
        logic [3:0]  rm, wm;
        logic [31:0] wd;

        inp = '0;

        // Pick whether to generate a hit or miss.
        std::randomize(do_hit);

        if (do_hit) begin
            // If we're generating a hit, we need to request an address that's
            // actually in the cache. Call:
            logic [31:0] cached_addrs[$]; // queue
            get_cached_addresses(cached_addrs);
            // get_cached_addresses(); Write this function to query golden tag
            // arrays, then fill out inp.address and other inp fields.

            if(cached_addrs.size() != 0) begin
                int idx, n;
                n = cached_addrs.size();
                std::randomize(idx) with {idx >= 0; idx < n;};
                std::randomize(word_idx);

                inp.line_addr  = cached_addrs[idx]; 
                inp.address = {inp.line_addr[31:5], word_idx, 2'b00};
                inp.set_index = inp.address[8:5];
                inp.tag = inp.address[31:9];
                inp.word_idx = word_idx;
                inp.force_miss = 1'b0;

                std::randomize(tr);
                inp.transaction_type = tr;

                if (tr == 1'b0) begin
                    std::randomize(rm) with { rm != 4'b0000; };
                    inp.rmask = rm;
                    inp.wmask = 4'b0000;
                end else begin
                    std::randomize(wm) with { wm != 4'b0000; };
                    std::randomize(wd);
                    inp.wmask = wm;
                    inp.wdata = wd;
                    inp.rmask = 4'b0000;
                end

                inp.dfp_rdata = '0; // N/A

                return inp;
            end
        end


        // do:
        // std::randomize(inp) with {...};
        // Since it's a miss, we must fill out inp.dfp_* signals.
        // inp.address can be completely random.
        std::randomize(set_idx);

        do begin
            std::randomize(tag_candidate);
            tag_conflicts = 1'b0;
            for(int way = 0; way < WAYS; way++) begin
                if(golden_valid[set_idx][way] && golden_tag[set_idx][way] == tag_candidate) begin
                    tag_conflicts = 1'b1;
                end
            end

            la_try = {tag_candidate, set_idx, 5'b0};
            have_mem = bit'(golden_mem.exists(la_try[31:5]));
        end while (tag_conflicts || !have_mem);

        std::randomize(word_idx);

        inp.tag = tag_candidate;
        inp.set_index = set_idx;
        inp.word_idx = word_idx;
        inp.line_addr = {inp.tag, inp.set_index, 5'b0};
        inp.address = {inp.tag, inp.set_index, inp.word_idx, 2'b00};
        inp.force_miss = 1'b1;

        std::randomize(tr);
        inp.transaction_type = tr;

        if (tr == 1'b0) begin
            std::randomize(rm) with { rm != 4'b0000; };
            inp.rmask = rm;
            inp.wmask = 4'b0000;
        end else begin
            std::randomize(wm) with { wm != 4'b0000; };
            std::randomize(wd);
            inp.wmask = wm;
            inp.wdata = wd;
            inp.rmask = 4'b0000;
        end

        la = {inp.tag, inp.set_index, 5'b0};
        inp.dfp_rdata = golden_mem[la[31:5]];

        return inp;

    endfunction : generate_input_transaction

    function automatic logic [2:0] plru_after_access(logic [2:0] cur, int way);
        logic [2:0] nxt;
        nxt = cur;

        case (way)
            0: begin nxt[0]=1'b0; nxt[1]=1'b0; end
            1: begin nxt[0]=1'b0; nxt[1]=1'b1; end
            2: begin nxt[0]=1'b1; nxt[2]=1'b0;  end
            3: begin nxt[0]=1'b1; nxt[2]=1'b1; end
            default: ;
        endcase
        return nxt;
    endfunction : plru_after_access

    function output_transaction_t golden_cache_do(input_transaction_t inp);
        output_transaction_t out;
        logic [3:0]  set;
        logic [22:0] tag;
        logic [2:0]  wi;
        logic is_read;
        logic is_write;
        bit hit;
        int hit_way;
        int victim_way;
        logic [2:0] plru_bits;
        logic [31:0] old_word, new_word, masked_read;
        logic [LINE_BITS-1:0] line_old, line_new;
        // Do operations on the arrays, and fill up "out" correctly. Use "="
        // assignment here: this is not RTL. It is a behavioral software model 
        // of the cache.
        out = '0;

        set  = inp.set_index;
        tag = inp.tag;
        wi = inp.word_idx;
        is_read  = (inp.transaction_type == 1'b0);
        is_write = (inp.transaction_type == 1'b1);

        // --------- hit detect ----------
        hit = 1'b0;
        hit_way = 0;
        for (int w = 0; w < WAYS; w++) begin
            if (golden_valid[set][w] && (golden_tag[set][w] == tag)) begin
            hit     = 1'b1;
            hit_way = w;
            break;
            end
        end

        // --------- convenience: PLRU decode (for miss victim) ----------
        plru_bits = golden_plru[set];

        if (plru_bits[0] == 1'b0) begin
            victim_way = (plru_bits[2] == 1'b0) ? 3 : 2;
        end else begin
            victim_way = (plru_bits[1] == 1'b0) ? 1 : 0;
        end

        if(hit) begin
            out.was_hit_initial  = 1'b1;
            out.expect_ufp_resp  = 1'b1;
            out.resp_latency_min = 8'd1;
            out.caused_allocate  = 1'b0;
            out.dfp_read_issued  = 1'b0;
            out.dfp_write_issued = 1'b0;

            line_old = golden_data[set][hit_way];

            if (is_read) begin
                old_word = line_old[wi*32 +: 32];
                masked_read  = 32'h0;
                for (int b=0; b<4; b++) begin
                    masked_read[b*8 +: 8] = inp.rmask[b] ? old_word[b*8 +: 8] : 8'h00;
                end
                out.returned_data = masked_read;
                out.returned_byte_valid = inp.rmask;

                golden_plru[set] = plru_after_access(golden_plru[set], hit_way);
            end else if (is_write) begin
                old_word = line_old[wi*32 +: 32];
                new_word = old_word;
                for (int b=0; b<4; b++) begin
                    if (inp.wmask[b]) new_word[b*8 +: 8] = inp.wdata[b*8 +: 8];
                end
                line_new = line_old;
                line_new[wi*32 +: 32] = new_word;

                golden_data [set][hit_way] = line_new;
                golden_dirty[set][hit_way] = 1'b1;

                golden_plru[set] = plru_after_access(golden_plru[set], hit_way);

                out.returned_data       = 32'h0;
                out.returned_byte_valid = 4'b0000;
 
            end

            return out;
        end

        // --------- MISS path ----------
        out.was_hit_initial  = 1'b0;
        out.caused_allocate  = 1'b1;
        out.dfp_read_issued  = 1'b1;
        out.dfp_addr_read    = {tag, set, 5'b0};
        out.dfp_allocate_rdata = inp.dfp_rdata;

        if (golden_dirty[set][victim_way]) begin
            out.caused_writeback  = 1'b1;
            out.dfp_write_issued  = 1'b1;
            out.dfp_addr_write    = {golden_tag[set][victim_way], set, 5'b0};
            out.dfp_writeback_data= golden_data[set][victim_way];
        end

        // ALLOCATE: install fetched line (then possibly modify for a write)
        line_new = inp.dfp_rdata; // if not provided, it's 0 by your generator
        golden_tag  [set][victim_way] = tag;
        golden_valid[set][victim_way] = 1'b1;
        golden_dirty[set][victim_way] = 1'b0;
        golden_data [set][victim_way] = line_new;

        if (is_read) begin
            old_word = golden_data[set][victim_way][wi*32 +: 32];
            masked_read = 32'h0;
            for (int b=0; b<4; b++) begin
                masked_read[b*8 +: 8] = inp.rmask[b] ? old_word[b*8 +: 8] : 8'h00;
            end
            out.returned_data = masked_read;
            out.returned_byte_valid = inp.rmask;

            // PLRU: mark filled way as MRU after access
            golden_plru[set] = plru_after_access(golden_plru[set], victim_way);
        end else if (is_write) begin
            old_word = golden_data[set][victim_way][wi*32 +: 32];
            new_word = old_word;
            for (int b=0; b<4; b++) begin
                if (inp.wmask[b]) new_word[b*8 +: 8] = inp.wdata[b*8 +: 8];
            end
            golden_data [set][victim_way][wi*32 +: 32] = new_word;
            golden_dirty[set][victim_way] = 1'b1;

            golden_plru[set] = plru_after_access(golden_plru[set], victim_way);

            out.returned_data = 32'h0;
            out.returned_byte_valid = 4'b0000;
        end

        out.expect_ufp_resp  = 1'b1;
        out.resp_latency_min = 8'd2;

        return out;

    endfunction : golden_cache_do

    task drive_dut(input input_transaction_t inp, output output_transaction_t out);
        // Do inp operation on the DUT by driving with "<=".
        // Fill out an output_transaction_t struct while doing so depending on
        // what the DUT does. Refer to mp_verif to see how to drive and
        // monitor DUT signals. It may be useful to use fork...join, or to
        // also take as input the golden model's output struct to make it
        // easier to drive.

        int cycles;
        bit captured_read_addr;
        bit captured_write_addr;
        bit captured_alloc_rdata;

        out = '0;
        cycles = 0;
        captured_read_addr   = 1'b0;
        captured_write_addr  = 1'b0;
        captured_alloc_rdata = 1'b0;

        @(posedge clk);
        ufp_addr  <= inp.address;
        ufp_rmask <= inp.rmask;
        ufp_wmask <= inp.wmask;
        ufp_wdata <= inp.wdata;

        do begin
            @(posedge clk);
            cycles++;

            // Detect first allocate read (DFP read) and capture aligned address.
            if (dfp_itf.read[0] && !captured_read_addr) begin
                out.dfp_read_issued = 1'b1;
                out.dfp_addr_read   = dfp_itf.addr[0];
                captured_read_addr  = 1'b1;
            end

            // Detect first writeback (DFP write) and capture addr+data.
            if (dfp_itf.write[0] && !captured_write_addr) begin
                out.dfp_write_issued   = 1'b1;
                out.dfp_addr_write     = dfp_itf.addr[0];   // 32B-aligned victim addr
                out.dfp_writeback_data = dfp_itf.wdata[0];  // full 256-bit line
                captured_write_addr    = 1'b1;
            end

            // When memory responds during a READ, capture the allocated line.
            // (simple_memory_256_wo_mask asserts resp for both ops; rdata valid only on reads)
            if (dfp_itf.resp[0] && dfp_itf.read[0] && !captured_alloc_rdata) begin
                out.dfp_allocate_rdata = dfp_itf.rdata[0];
                captured_alloc_rdata   = 1'b1;
            end

            if (ufp_resp) begin
                // Deassert for next cycle so DUT can't re-latch
                ufp_rmask <= '0;
                ufp_wmask <= '0;
                ufp_wdata <= '0;
            end
        end while (!ufp_resp);

        out.expect_ufp_resp    = 1'b1;
        out.resp_latency_min   = cycles[7:0];
        out.returned_data      = ufp_rdata;
        out.returned_byte_valid = inp.rmask;

        out.caused_allocate    = out.dfp_read_issued;
        out.caused_writeback   = out.dfp_write_issued;
        out.was_hit_initial    = ~(out.dfp_read_issued | out.dfp_write_issued);

    endtask : drive_dut

    function void compare_outputs(output_transaction_t golden_out, output_transaction_t dut_out);
        // Compare the output structs, and $error() if there's a mismatch.

        int err;
        logic [31:0] m;
        logic [31:0] exp_masked;
        logic [31:0] got_masked;

        err = 0;

        if (golden_out.expect_ufp_resp && !dut_out.expect_ufp_resp) begin
            $error("UFP: expected a response but DUT did not assert ufp_resp");
            err++;
        end
        if (golden_out.expect_ufp_resp) begin
            if (dut_out.resp_latency_min < golden_out.resp_latency_min) begin
            $error("UFP: response latency too short. got=%0d, min_expected=%0d",
                    dut_out.resp_latency_min, golden_out.resp_latency_min);
            err++;
            end
        end

        if (golden_out.was_hit_initial !== dut_out.was_hit_initial) begin
            $error("PATH: initial-hit classification mismatch. expected=%0b got=%0b",
                golden_out.was_hit_initial, dut_out.was_hit_initial);
            err++;
        end

        if (golden_out.caused_allocate !== dut_out.dfp_read_issued) begin
            $error("DFP: allocate/read issued mismatch. expected=%0b got=%0b",
                golden_out.caused_allocate, dut_out.dfp_read_issued);
            err++;
        end

        if (golden_out.caused_allocate) begin
            if (dut_out.dfp_addr_read[4:0] !== 5'b0) begin
                $error("DFP: allocate address not 32B-aligned. addr=%h", dut_out.dfp_addr_read);
                err++;
            end
            if (golden_out.dfp_addr_read !== dut_out.dfp_addr_read) begin
                $error("DFP: allocate address mismatch. expected=%h got=%h",
                    golden_out.dfp_addr_read, dut_out.dfp_addr_read);
                err++;
            end
            if ($isunknown(dut_out.dfp_allocate_rdata)) begin
                $error("DFP: allocate rdata contains 'x");
                err++;
            end
            if (golden_out.dfp_allocate_rdata !== dut_out.dfp_allocate_rdata) begin
                $error("DFP: allocate rdata mismatch.");
                err++;
            end
        end

        if (golden_out.caused_writeback !== dut_out.dfp_write_issued) begin
            $error("DFP: writeback issued mismatch. expected=%0b got=%0b",
                golden_out.caused_writeback, dut_out.dfp_write_issued);
            err++;
        end

        if (golden_out.caused_writeback) begin
            if (dut_out.dfp_addr_write[4:0] !== 5'b0) begin
                $error("DFP: writeback address not 32B-aligned. addr=%h", dut_out.dfp_addr_write);
                err++;
            end
            if (golden_out.dfp_addr_write !== dut_out.dfp_addr_write) begin
                $error("DFP: writeback address mismatch. expected=%h got=%h",
                    golden_out.dfp_addr_write, dut_out.dfp_addr_write);
                err++;
            end
            if (golden_out.dfp_writeback_data !== dut_out.dfp_writeback_data) begin
                $error("DFP: writeback data mismatch.");
                err++;
            end
        end

        if (golden_out.expect_ufp_resp) begin
            m = { {8{golden_out.returned_byte_valid[3]}},
                {8{golden_out.returned_byte_valid[2]}},
                {8{golden_out.returned_byte_valid[1]}},
                {8{golden_out.returned_byte_valid[0]}} };

            exp_masked = golden_out.returned_data & m;
            got_masked = dut_out.returned_data    & m;

            if (exp_masked !== got_masked) begin
                $error("UFP: returned data mismatch (masked). expected=%h got=%h mask=%b",
                    exp_masked, got_masked, golden_out.returned_byte_valid);
                err++;
            end
        end

        if (golden_out.was_hit_initial && (dut_out.dfp_read_issued || dut_out.dfp_write_issued)) begin
            $error("PATH: expected pure hit, but DUT issued DFP traffic (read=%0b write=%0b).",
                dut_out.dfp_read_issued, dut_out.dfp_write_issued);
            err++;
        end

        if (err == 0) begin
            $display("COMPARE: PASS");
        end

    endfunction : compare_outputs

    task automatic print_input(string tag, input_transaction_t i);
        $display("[%s] INP  addr=%h  line=%h  tag=%h  set=%0d  word=%0d  type=%s  rmask=%b  wmask=%b  wdata=%h  force_miss=%0b",
                tag, i.address, i.line_addr, i.tag, i.set_index, i.word_idx,
                (i.transaction_type ? "WRITE" : "READ"), i.rmask, i.wmask, i.wdata, i.force_miss);
        $display("[%s] INP  dfp_rdata=%h", tag, i.dfp_rdata);
    endtask

    task automatic print_output(string tag, output_transaction_t o);
        $display("[%s] OUT  was_hit_initial=%0b  caused_alloc=%0b  caused_wb=%0b  expect_resp=%0b  min_lat=%0d",
                tag, o.was_hit_initial, o.caused_allocate, o.caused_writeback, o.expect_ufp_resp, o.resp_latency_min);
        $display("[%s] OUT  ret_data=%h  ret_valid=%b", tag, o.returned_data, o.returned_byte_valid);
        $display("[%s] OUT  dfp_read=%0b  dfp_write=%0b  dfp_addr_read=%h  dfp_addr_write=%h",
                tag, o.dfp_read_issued, o.dfp_write_issued, o.dfp_addr_read, o.dfp_addr_write);
        $display("[%s] OUT  dfp_alloc_rdata=%h", tag, o.dfp_allocate_rdata);
        $display("[%s] OUT  dfp_wb_data   =%h", tag, o.dfp_writeback_data);
    endtask

    initial begin
        int num_txn;

        ufp_addr  = '0;
        ufp_rmask = '0;
        ufp_wmask = '0;
        ufp_wdata = '0;

        for (int s = 0; s < SETS; s++) begin
            golden_plru[s] = '0; // defined reset state
            for (int w = 0; w < WAYS; w++) begin
                golden_valid[s][w] = 1'b0;
                golden_dirty[s][w] = 1'b0;
                golden_tag  [s][w] = '0;
                golden_data [s][w] = '0;
            end
        end

        $fsdbDumpon();
        rst = 1'b1;
        repeat (5) @(posedge clk);
        rst = 1'b0;
        @(posedge clk);

        num_txn = 100; 
        for (int t = 0; t < num_txn; t++) begin
            input_transaction_t  inp;
            output_transaction_t golden_out, dut_out;

            inp = generate_input_transaction();
            golden_out  = golden_cache_do(inp);
            drive_dut(inp, dut_out);

            if (VERBOSE) begin
                $display("\n==== TXN %0d ====", t);
                print_input ("GOLD", inp);
                print_output("GOLD", golden_out);
                print_output("DUT ", dut_out);
            end

            compare_outputs(golden_out, dut_out);

            if (dut_out.dfp_write_issued) begin
                golden_mem[dut_out.dfp_addr_write[31:5]] = dut_out.dfp_writeback_data;
            end

            if (dfp_itf.error) begin
                $error("TB: Memory interface flagged protocol ERROR on txn %0d", t);
            end
        end

        $display("TB: Completed %0d transactions.", num_txn);
        $finish;
    end

endmodule : top_tb
