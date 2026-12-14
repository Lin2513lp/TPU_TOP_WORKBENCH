`timescale 1ns/1ps
`default_nettype none

module ahb_slave (
    /* AHB-Lite bus interface */
    input  wire logic        ahb_clk,
    input  wire logic        tpu_rst_n,
    input  wire logic        hsel,
    input  wire logic [2:0]  hsize,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire logic [31:0] haddr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire logic [2:0]  hburst,
    input  wire logic [1:0]  htrans,
    input  wire logic        hwrite,
    input  wire logic [31:0] hwdata,
    input  wire logic        hreadyin,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire logic [3:0]  hprot,
    /* verilator lint_on UNUSEDSIGNAL */

    /* HREADYOUT of this slave; HRESP/HRDATA belong to the current data phase. */
    output logic        hready,
    output logic [31:0] hrdata,
    output logic        hresp,

    /* Internal register-map interface */
    input  wire logic [31:0] ahb_rd_data,
    /* 10-bit register word index: HADDR[11:2], not a byte offset. */
    output logic [9:0]  ahb_addr,
    output logic [31:0] ahb_wr_data,
    output logic        ahb_wr_en,
    output logic        ahb_rd_en
);

    localparam logic [1:0] HTRANS_NONSEQ = 2'b10;
    localparam logic [2:0] HSIZE_WORD     = 3'b010;
    localparam logic [2:0] HBURST_SINGLE  = 3'b000;

    /*
     * Standard AHB-Lite address/data pipeline. "state" is the DATA phase that
     * is currently on the bus (registered at the edge that accepted its
     * address phase):
     *
     * IDLE:        no data phase owned by this slave. HREADYOUT=1, OKAY.
     * SAMPLE_DATA: legal write data phase. Zero wait: register write uses
     *              the current HWDATA and the cached word address, and takes
     *              effect at this phase's completing edge.
     * SEND_DATA:   legal read data phase. Zero wait: HRDATA is the
     *              combinational register read of the cached word address.
     * ERROR_1:     first ERROR cycle, HREADYOUT=0, HRESP=1. No address is
     *              accepted at the end of this cycle.
     * ERROR_2:     second ERROR cycle, HREADYOUT=1, HRESP=1 (completion).
     *
     * An address phase is accepted only at a rising edge where this slave's
     * current data phase completes (every state except ERROR_1) and the bus
     * shows HSEL && HTRANS[1] && HREADYIN. The same edge that completes a
     * read, write or ERROR_2 may accept the next transfer (back-to-back), or
     * return to IDLE when the master issues IDLE / deselects. ERROR states
     * never access the register map. Outputs depend only on the registered
     * data-phase state and cached address, never combinationally on HREADYIN.
     *
     * Encoding keeps the historical values; 3'b001 (old SAMPLE_ADDR_CTR) is
     * no longer used and falls into default (treated as IDLE).
     */
    localparam logic [2:0] IDLE        = 3'b000;
    localparam logic [2:0] SAMPLE_DATA = 3'b010;
    localparam logic [2:0] SEND_DATA   = 3'b011;
    localparam logic [2:0] ERROR_1     = 3'b100;
    localparam logic [2:0] ERROR_2     = 3'b101;

    logic [2:0] state;
    logic [2:0] next_state;

    /* Word address cached at the address-phase acceptance edge. */
    logic [9:0] haddr_r;

    logic data_phase_done;   // this slave's HREADYOUT for the current data phase
    logic accept;            // address phase accepted at the next rising edge
    logic legal_transfer;

    function automatic logic address_is_mapped(input logic [9:0] word_address);
        begin
            /*
             * Register-map addresses are word indices. 0x009..0x018 is
             * the 16-entry PE data array; 0x100..0x104 is the report area (DONE RO).
             * 0x105 is the independent TPU clock-gating enable register.
             * 0x106 is the read-only independent error-flag report register.
             */
            address_is_mapped = (word_address <= 10'h018)
                             || ((word_address >= 10'h100)
                              && (word_address <= 10'h106));
        end
    endfunction

    /* Current data phase completes at the next edge unless in ERROR_1. */
    assign data_phase_done = (state != ERROR_1);

    /* Standard address-phase handshake: HSEL && HTRANS[1] && HREADYIN. */
    assign accept = data_phase_done && hsel && htrans[1] && hreadyin;

    assign legal_transfer = (htrans == HTRANS_NONSEQ)
                         && (hsize == HSIZE_WORD)
                         && (hburst == HBURST_SINGLE)
                         && (haddr[1:0] == 2'b00)
                         && address_is_mapped(haddr[11:2]);

    // Stage 1: data-phase state register and address cache.
    always_ff @(posedge ahb_clk or negedge tpu_rst_n) begin
        if (!tpu_rst_n) begin
            state   <= IDLE;
            haddr_r <= 10'h000;
        end else begin
            state <= next_state;
            if (accept) begin
                haddr_r <= haddr[11:2];
            end
        end
    end

    // Stage 2: next data phase.
    always_comb begin
        next_state = IDLE;

        unique case (state)
            ERROR_1: begin
                /* Wait state of the ERROR response: nothing is accepted. */
                next_state = ERROR_2;
            end

            IDLE,
            SAMPLE_DATA,
            SEND_DATA,
            ERROR_2: begin
                if (accept) begin
                    if (!legal_transfer) begin
                        next_state = ERROR_1;
                    end else if (hwrite) begin
                        next_state = SAMPLE_DATA;
                    end else begin
                        next_state = SEND_DATA;
                    end
                end else begin
                    next_state = IDLE;
                end
            end

            default: begin
                next_state = IDLE;
            end
        endcase
    end

    // Stage 3: response and register-map access for the current data phase.
    always_comb begin
        hready      = 1'b1;
        hresp       = 1'b0;
        hrdata      = 32'h0000_0000;
        ahb_addr    = haddr_r;
        ahb_wr_data = hwdata;
        ahb_wr_en   = 1'b0;
        ahb_rd_en   = 1'b0;

        unique case (state)
            IDLE: begin
                hready = 1'b1;
            end

            SAMPLE_DATA: begin
                hready    = 1'b1;
                ahb_wr_en = 1'b1;
            end

            SEND_DATA: begin
                hready    = 1'b1;
                ahb_rd_en = 1'b1;
                hrdata    = ahb_rd_data;
            end

            ERROR_1: begin
                hready = 1'b0;
                hresp  = 1'b1;
            end

            ERROR_2: begin
                hready = 1'b1;
                hresp  = 1'b1;
            end

            default: begin
                hready = 1'b1;
            end
        endcase
    end

endmodule

`default_nettype wire
