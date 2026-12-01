SHELL := /bin/bash

# ============================================================
#  Shared Makefile fragment for every Week*/ directory.
#  A week's Makefile only sets: NAME, TOP, SRCS, COMMON, TBS (and maybe ADC)
#  then includes this file.
#
#    make check   lint + sim + bit   (the whole automated test)
#    make sim     self-checking testbenches
#    make lint    verilator lint (what VSCode shows)
#    make bit     syn + place&route + bitgen -> build/<NAME>.bit
#    make prog    download build/<NAME>.bit over USB-JTAG
#    make id      read the cable / device id
#    make report  pin + area report of the last build
#    make wave    open the VCDs of the last sim
#    make clean
# ============================================================

TD      ?= /opt/td/bin/td.sh
FAMILY  ?= EG4
DEVICE  ?= EG4S20BG256
# TD_ROOT is reserved by TD itself -> never export TD_* here.
# import_device wants a BARE db name; it resolves it against TD's arch dir.
DBFILE  ?= eagle_s20.db
ADC     ?= constraints/pins.adc
NAME    ?= $(notdir $(CURDIR))
TOP     ?= top
COMMON  ?=
SRCS    ?=
TBS     ?=
PROG_MODE ?= jtag

FLOW    := flow
BUILD   := build
BIT     := $(BUILD)/$(NAME).bit
LOG     := $(BUILD)/build.log
ERRPAT  := [A-Z]+-[0-9]+ ERROR

export EXP_ROOT   := $(CURDIR)
export EXP_FAMILY := $(FAMILY)
export EXP_DEVICE := $(DEVICE)
export EXP_DBFILE := $(DBFILE)
export EXP_TOP    := $(TOP)
export EXP_ADC    := $(ADC)
export EXP_SRCS   := $(SRCS)
export EXP_BUILD  := $(CURDIR)/$(BUILD)
export EXP_NAME   := $(NAME)
export EXP_BIT    := $(CURDIR)/$(BIT)
export EXP_BITNAME:= $(NAME).bit
export EXP_PROG_MODE := $(PROG_MODE)

.PHONY: all help check sync sim lint wave bit prog id report clean

help:
	@echo "make check   lint + sim + bit (full automated test)"
	@echo "make sim     self-checking testbenches"
	@echo "make lint    verilator lint"
	@echo "make bit     syn + P&R + bitgen -> $(BIT)"
	@echo "make prog    download $(BIT) over USB-JTAG"
	@echo "make id      read cable / device id"
	@echo "make wave    gtkwave the last VCDs"
	@echo "make clean"

all: check

# ---- shared modules are the single source of truth in ../common ----
sync: $(addprefix ../common/,$(COMMON))
	@set -e; for f in $(COMMON); do cmp -s ../common/$$f $$f || cp ../common/$$f $$f; done

check: lint sim bit

sim: sync
	@mkdir -p $(BUILD)
	@set -o pipefail; $(FLOW)/runsim.sh "$(SRCS)" $(TBS) 2>&1 | tee $(BUILD)/sim.log

lint:
	@verilator --lint-only -Wall --language 1364-2005 -Wno-fatal -Wno-DECLFILENAME -Isrc --top-module $(TOP) $(SRCS) \
	    && echo "lint: clean"

wave:
	@ls sim/*.vcd >/dev/null 2>&1 || { echo "no VCD yet -- run make sim first"; exit 1; }
	@gtkwave sim/*.vcd &

bit: sync $(BIT)

$(BIT): $(SRCS) $(ADC) $(FLOW)/td_build.tcl
	@mkdir -p $(BUILD)
	@cd $(BUILD) && echo 'source $(CURDIR)/$(FLOW)/td_build.tcl' | $(TD) > build.log 2>&1 || true
	@if grep -qE '$(ERRPAT)' $(LOG); then \
	    echo "!! build FAILED"; grep -E '$(ERRPAT)' $(LOG) | head -20; exit 1; fi
	@test -s $@ || { echo "!! no bitstream produced, see $(LOG)"; exit 1; }
	@echo "ok  $@  ($$(stat -c%s $@) bytes)"

prog: $(BIT)
	@cd $(BUILD) && echo 'source $(CURDIR)/$(FLOW)/td_prog.tcl' | $(TD) > prog.log 2>&1 || true
	@if grep -qE '$(ERRPAT)' $(BUILD)/prog.log; then \
	    echo "!! programming FAILED"; grep -E '$(ERRPAT)' $(BUILD)/prog.log | head -20; exit 1; fi
	@if ! grep -aq 'Chip validation success' $(BUILD)/prog.log; then \
	    echo "!! cable found but chip validation failed"; exit 1; fi
	@grep -aE 'cable ok, device|Chip validation success' $(BUILD)/prog.log
	@echo "ok  $(NAME) programmed -> $(BIT)"

id:
	@mkdir -p $(BUILD)
	@cd $(BUILD) && echo 'read_device_id' | $(TD) 2>&1 | grep -E '^EAGLE|^EG4'

report:
	@test -f $(BUILD)/io.rpt && cat $(BUILD)/io.rpt || echo "no build yet -- run make bit"
	@test -f $(BUILD)/area.rpt && cat $(BUILD)/area.rpt || true

clean:
	rm -rf $(BUILD) sim *.vcd
