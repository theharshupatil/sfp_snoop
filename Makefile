# ============================================================================
# fso_sfp -- local simulation flow (Icarus Verilog + Verilator lint)
#   make sim_uart     uart_tx            (write this first)
#   make sim_i2c      i2c_master
#   make sim_reader   sfp_ddm_reader + i2c_master
#   make sim_fmt      report_fmt + uart_tx
#   make sim_fmt_ts   report_fmt with TIMESTAMP=1 (T=hhhhhhhh lines)
#   make sim_top      whole design (top.v with IBUFDS stub)
#   make all_sims     everything, in order
#   make lint         Verilator lint of the RTL
#   make wave_<name>  open build/tb_<name>.vcd in Surfer, e.g. make wave_uart_tx
# Override RTL location for experiments:  make sim_uart RTL=other_dir
# ============================================================================
RTL  ?= rtl
SIM  := sim
BLD  := build
IV   := iverilog -g2012 -Wall -Wno-timescale -I$(SIM)
VVP  := vvp -n

COMMON := $(SIM)/kc705_i2c_model.v $(SIM)/uart_monitor.v

.PHONY: all_sims sim_uart sim_i2c sim_reader sim_fmt sim_fmt_ts sim_top lint clean

$(BLD):
	@mkdir -p $(BLD)

sim_uart: | $(BLD)
	$(IV) -s tb_uart_tx -o $(BLD)/tb_uart_tx.vvp \
	    $(SIM)/tb_uart_tx.v $(SIM)/uart_monitor.v $(RTL)/uart_tx.v
	$(VVP) $(BLD)/tb_uart_tx.vvp

sim_i2c: | $(BLD)
	$(IV) -s tb_i2c_master -o $(BLD)/tb_i2c_master.vvp \
	    $(SIM)/tb_i2c_master.v $(COMMON) $(RTL)/i2c_master.v
	$(VVP) $(BLD)/tb_i2c_master.vvp

sim_reader: | $(BLD)
	$(IV) -s tb_sfp_ddm_reader -o $(BLD)/tb_sfp_ddm_reader.vvp \
	    $(SIM)/tb_sfp_ddm_reader.v $(COMMON) $(RTL)/i2c_master.v $(RTL)/sfp_ddm_reader.v
	$(VVP) $(BLD)/tb_sfp_ddm_reader.vvp

sim_fmt: | $(BLD)
	$(IV) -s tb_report_fmt -o $(BLD)/tb_report_fmt.vvp \
	    $(SIM)/tb_report_fmt.v $(SIM)/uart_monitor.v $(RTL)/report_fmt.v $(RTL)/uart_tx.v
	$(VVP) $(BLD)/tb_report_fmt.vvp

sim_fmt_ts: | $(BLD)
	$(IV) -s tb_report_fmt_ts -o $(BLD)/tb_report_fmt_ts.vvp \
	    $(SIM)/tb_report_fmt_ts.v $(SIM)/uart_monitor.v $(RTL)/report_fmt.v $(RTL)/uart_tx.v
	$(VVP) $(BLD)/tb_report_fmt_ts.vvp

sim_top: | $(BLD)
	$(IV) -s tb_top -o $(BLD)/tb_top.vvp \
	    $(SIM)/tb_top.v $(COMMON) $(SIM)/stubs/IBUFDS.v $(RTL)/*.v
	$(VVP) $(BLD)/tb_top.vvp

all_sims: sim_uart sim_i2c sim_reader sim_fmt sim_fmt_ts sim_top

lint:
	verilator --lint-only -Wall -Wno-DECLFILENAME $(SIM)/stubs/IBUFDS.v $(RTL)/*.v --top-module top

wave_%:
	surfer $(BLD)/tb_$*.vcd &

clean:
	rm -rf $(BLD)
