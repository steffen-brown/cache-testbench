module cache
import cache_types_pkg::*;
(
    input   logic           clk,
    input   logic           rst,

    // cpu side signals, ufp -> upward facing port
    input   logic   [31:0]  ufp_addr,
    input   logic   [3:0]   ufp_rmask,
    input   logic   [3:0]   ufp_wmask,
    output  logic   [31:0]  ufp_rdata,
    input   logic   [31:0]  ufp_wdata,
    output  logic           ufp_resp,

    // memory side signals, dfp -> downward facing port
    output  logic   [31:0]  dfp_addr,
    output  logic           dfp_read,
    output  logic           dfp_write,
    input   logic   [255:0] dfp_rdata,
    output  logic   [255:0] dfp_wdata,
    input   logic           dfp_resp
);

    // Global wires for all 4 way 
    logic [3:0] set_index;

    // Wires for all 4 ways of data_array
    logic data_csb;
    logic [3:0] data_web;
    logic [31:0] data_wmask [0:3];
    logic [255:0] data_din;
    logic [255:0] data_dout [0:3];

    // Wire for all 4 ways of tag_array
    logic tag_csb;
    logic [3:0] tag_web;
    logic [22:0] tag_din;
    logic [22:0] tag_dout [0:3];

    // Wire for all 4 ways of valid_bit array
    logic valid_csb;
    logic [3:0] valid_web;
    logic valid_din;
    logic [3:0] valid_dout;

    // Wire for all 4 ways of dirty_bit array
    logic dirty_csb;
    logic [3:0] dirty_web;
    logic dirty_din;
    logic [3:0] dirty_dout;

    // PLRU wires
    logic plru_csb;
    logic plru_web;
    logic [2:0] plru_din;
    logic [2:0] plru_dout;

    // Cache state
    logic [1:0] state;
    logic [1:0] state_next;

    // upstream input latches
    logic [31:0] ufp_addr_latched;
    logic [3:0] ufp_rmask_latched;
    logic [3:0] ufp_wmask_latched;
    logic [31:0] ufp_wdata_latched;
    logic cycle_latch_active;

    logic [31:0] ufp_addr_latched_next;
    logic [3:0] ufp_rmask_latched_next;
    logic [3:0] ufp_wmask_latched_next;
    logic [31:0] ufp_wdata_latched_next;
    logic cycle_latch_active_next;

    // effective upstream input values
    //logic [31:0] ufp_addr_eff;
    // logic [3:0] ufp_rmask_eff;
    // logic [3:0] ufp_wmask_eff;
    // logic [31:0] ufp_wdata_eff;

    // HIT state intermediate signals
    logic hit_sucs;
    logic [1:0] hit_way;
    logic [2:0] offset;
    logic [31:0] widened_rmask;
    logic [255:0] din_line;
    logic [31:0] din_mask;
    logic [2:0] din_prlu;
    logic [1:0] evict_way;

    // HIT future latched values
    logic [1:0] evict_way_latched;
    logic [255:0] wb_data_latch;
    logic [31:0] wb_addr_latch;

    logic [1:0] evict_way_latched_next;
    logic [255:0] wb_data_latch_next;
    logic [31:0] wb_addr_latch_next;

    generate for (genvar i = 0; i < 4; i++) begin : arrays
        mp_cache_data_array data_array (
            .clk0       (clk),
            .csb0       (data_csb),
            .web0       (data_web[i]),
            .wmask0     (data_wmask[i]),
            .addr0      (set_index),
            .din0       (data_din),
            .dout0      (data_dout[i])
        );
        mp_cache_tag_array tag_array (
            .clk0       (clk),
            .csb0       (tag_csb),
            .web0       (tag_web[i]),
            .addr0      (set_index),
            .din0       (tag_din),
            .dout0      (tag_dout[i])
        );
        sp_ff_array valid_array (
            .clk0       (clk),
            .rst0       (rst),
            .csb0       (valid_csb),
            .web0       (valid_web[i]),
            .addr0      (set_index),
            .din0       (valid_din),
            .dout0      (valid_dout[i])
        );

        sp_ff_array dirty (
            .clk0       (clk),
            .rst0       (rst),
            .csb0       (dirty_csb),
            .web0       (dirty_web[i]),
            .addr0      (set_index),
            .din0       (dirty_din),
            .dout0      (dirty_dout[i])
        );
    end endgenerate

    sp_ff_array #(
        .WIDTH      (3)
    ) lru_array (
        .clk0       (clk),
        .rst0       (rst),
        .csb0       (plru_csb),
        .web0       (plru_web),
        .addr0      (set_index),
        .din0       (plru_din),
        .dout0      (plru_dout)
    );

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= IDLE;

            ufp_addr_latched <= '0;
            ufp_rmask_latched <= '0;
            ufp_wmask_latched <= '0;
            ufp_wdata_latched <= '0;
            cycle_latch_active <= '0;

            evict_way_latched <= '0;
            wb_data_latch <= '0;
            wb_addr_latch <= '0;
        end else begin
            // Advance state
            state <= state_next;

            // Advance downstream input latches
            ufp_addr_latched <= ufp_addr_latched_next;
            ufp_rmask_latched <= ufp_rmask_latched_next;
            ufp_wmask_latched <= ufp_wmask_latched_next;
            ufp_wdata_latched <= ufp_wdata_latched_next;

            cycle_latch_active <= cycle_latch_active_next;

            // Advance HIT latched values
            evict_way_latched <= evict_way_latched_next;
            wb_addr_latch <= wb_addr_latch_next;
            wb_data_latch <= wb_data_latch_next;
        end
    end

    always_comb begin
        state_next = state;

        // Keep downstream data latched 
        ufp_addr_latched_next = ufp_addr_latched;
        ufp_rmask_latched_next = ufp_rmask_latched;
        ufp_wmask_latched_next = ufp_wmask_latched;
        ufp_wdata_latched_next = ufp_wdata_latched;

        cycle_latch_active_next = cycle_latch_active;

        // Keep HIT latched values the same when not in hit miss state
        evict_way_latched_next = evict_way_latched;
        wb_data_latch_next = wb_data_latch;
        wb_addr_latch_next = wb_addr_latch;


        // Set effective upstream input signals
        // ufp_addr_eff = cycle_latch_active ? ufp_addr_latched : ufp_addr;
        // ufp_rmask_eff = cycle_latch_active ? ufp_rmask_latched : ufp_rmask;
        // ufp_wmask_eff = cycle_latch_active ? ufp_wmask_latched : ufp_wmask;
        // ufp_wdata_eff = cycle_latch_active ? ufp_wdata_latched : ufp_wdata;

        // Data_array default values
        data_csb = 1'b1;
        data_web = 4'b1111;
        // Tag_array default values
        tag_csb = 1'b1;
        tag_web = 4'b1111;
        // Valid_bit array default values
        valid_csb = 1'b1;
        valid_web = 4'b1111;
        // Dirty_bit default values
        dirty_csb = 1'b1;
        dirty_web = 4'b1111;
        // PLRU default values
        plru_csb = 1'b1;
        plru_web = 1'b1;

        // Default up/down stream data states
        ufp_rdata = 32'b0;
        dfp_wdata = 256'b0;
        
        // Upstream resp should be 0 in most cases
        ufp_resp = 1'b0;

        // Downstreamed disabled in most cases
        dfp_write = 1'b0;
        dfp_read = 1'b0;

        set_index = ufp_addr_latched[8:5];

        data_wmask[0] = '0;
        data_wmask[1] = '0;
        data_wmask[2] = '0;
        data_wmask[3] = '0;

        tag_din   = '0;
        valid_din = 1'b0;
        dirty_din = 1'b0;
        plru_din  = plru_dout;
        data_din = '0;

        dfp_addr = '0;

        case (state)
            IDLE: begin
                // Set read index based on index bits from effective address
                set_index = ufp_addr[8:5];

                // Set tag/data SRAM inputs and dirty/valid/plru arrays to read data for next cycle
                data_csb = 1'b0;
                tag_csb = 1'b0;
                valid_csb = 1'b0;
                dirty_csb = 1'b0;
                plru_csb = 1'b0;

                // NEXT STATE: Go to HIT if these is a new memory request OR there's still one active
                if (ufp_rmask != 4'b0 || ufp_wmask != 4'b0) begin
                    state_next = HIT;
                end
            end

            HIT: begin
                hit_sucs = 1'b0;
                hit_way = 2'b00;

                // Check if there's a hit and on what way
                if ((tag_dout[0] == ufp_addr_latched[31:9]) && valid_dout[0]) begin
                    hit_sucs = 1'b1;
                    hit_way = 2'b00;
                end else if ((tag_dout[1] == ufp_addr_latched[31:9]) && valid_dout[1]) begin
                    hit_sucs = 1'b1;
                    hit_way = 2'b01;
                end else if ((tag_dout[2] == ufp_addr_latched[31:9]) && valid_dout[2]) begin
                    hit_sucs = 1'b1;
                    hit_way = 2'b10;
                end else if ((tag_dout[3] == ufp_addr_latched[31:9]) && valid_dout[3]) begin
                    hit_sucs = 1'b1;
                    hit_way = 2'b11;
                end

                offset = ufp_addr_latched[4:2];
                widened_rmask = {{8{ufp_rmask_latched[3]}}, {8{ufp_rmask_latched[2]}}, {8{ufp_rmask_latched[1]}}, {8{ufp_rmask_latched[0]}}};

                set_index = ufp_addr_latched[8:5];

                // Cache hit!
                if(hit_sucs) begin
                    
                    // Update PRLU
                    case (hit_way) 
                        2'b00 : din_prlu = {plru_dout[2], 1'b0, 1'b0};
                        2'b01 : din_prlu = {plru_dout[2], 1'b1, 1'b0};
                        2'b10 : din_prlu = {1'b0, plru_dout[1], 1'b1};
                        2'b11 : din_prlu = {1'b1, plru_dout[1], 1'b1};
                    endcase
                    plru_csb = 1'b0;
                    plru_web = 1'b0;
                    plru_din = din_prlu;

                    ufp_resp = 1'b1;

                    // If memory request is/was a read
                    if(ufp_rmask_latched != 4'b0) begin
                        ufp_rdata = data_dout[hit_way][offset*32 +: 32] & widened_rmask;

                    // If memory request is/was a write
                    end else if (ufp_wmask_latched != 4'b0) begin
                        // Write the data to cache way
                        data_csb = 1'b0;
                        data_web[hit_way] = 1'b0;

                        din_mask = '0;
                        din_mask[offset*4 +: 4] = ufp_wmask_latched;
                        data_wmask[hit_way] = din_mask;

                        din_line = '0;
                        din_line[offset * 32 +: 32] = ufp_wdata_latched;
                        data_din = din_line;

                        // Mark that data as dirty
                        dirty_csb = 1'b0;
                        dirty_web[hit_way] = 1'b0;
                        dirty_din = 1'b1;
                    end

                    // NEXT STATE: Always IDLE
                    state_next = IDLE;

                // Cache miss :(
                end else begin
                    // Determine way to-be-evicted
                    if(plru_dout[0] == 1'b0) begin
                        if(plru_dout[2] == 1'b0) begin
                            evict_way = 2'b11;
                        end else begin
                            evict_way = 2'b10;
                        end
                    end else begin
                        if(plru_dout[1] == 1'b0) begin
                            evict_way = 2'b01;
                        end else begin
                            evict_way = 2'b00;
                        end
                    end

                    evict_way_latched_next = evict_way;
                    wb_data_latch_next = data_dout[evict_way];
                    wb_addr_latch_next = {tag_dout[evict_way], set_index, 5'b0};

                    // NEXT STATE to writeback when the block to be evicted is dirty. Otherwise, go to fetch new block immedately
                    state_next = dirty_dout[evict_way] ? WRITEBACK : ALLOCATE;
                end
            end

            WRITEBACK: begin
                // Put the block to be wrote back on downstream write line and enable
                dfp_write = 1'b1;
                dfp_wdata = wb_data_latch;
                dfp_addr = wb_addr_latch;

                // NEXT STATE only advance to allocate when downstream memory is ready
                if (dfp_resp) begin
                    state_next = ALLOCATE;
                end
            end

            ALLOCATE: begin
                // Read from memory updated block
                dfp_read = 1'b1;
                dfp_addr = {ufp_addr_latched[31:5], 5'b0};
                
                // update the TAG / Data array using latched
                tag_csb = !dfp_resp;
                data_csb = !dfp_resp;

                tag_web[evict_way_latched] = 1'b0;
                data_web[evict_way_latched] = 1'b0;

                set_index = ufp_addr_latched[8:5];

                data_wmask[evict_way_latched] = 32'hFFFFFFFF;
                data_din = dfp_rdata;
                tag_din = ufp_addr_latched[31:9];

                // Set valid to 1 and dirty to zero for this new block
                dirty_csb = !dfp_resp;
                dirty_web[evict_way_latched] = 1'b0;
                dirty_din = 1'b0;

                valid_csb = !dfp_resp;
                valid_web[evict_way_latched] = 1'b0;
                valid_din = 1'b1;

                if (dfp_resp) begin
                    state_next = IDLE;
                end
            end
        endcase


        // Save upstream inputs locally
        if(ufp_resp) begin
            cycle_latch_active_next = 1'b0;
        end else if ((ufp_rmask != 4'b0 || ufp_wmask != 4'b0) && cycle_latch_active == 1'b0) begin
            ufp_addr_latched_next = ufp_addr;
            ufp_rmask_latched_next = ufp_rmask;
            ufp_wmask_latched_next = ufp_wmask;
            ufp_wdata_latched_next = ufp_wdata;

            cycle_latch_active_next = 1'b1;
        end
    end

endmodule
