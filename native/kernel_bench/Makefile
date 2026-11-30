# kernel_bench：4つのカーネルの1コア計測（2026-11-30）。
# 自前ビルドの PLASMA と OpenBLAS（GCC、libgomp）にリンクする。RPATH（--disable-new-dtags）なので LD_LIBRARY_PATH より優先される。
#   別の場所のとき: make PLASMA=/path/to/plasma OPENBLAS=/path/to/openblas

CC = gcc
CFLAGS = -O2 -Wall -Wextra -fopenmp
PLASMA ?= $(HOME)/Library/plasma
OPENBLAS ?= $(HOME)/Library/openblas
BUILD = build

INC = -I$(PLASMA)/include -I$(PLASMA)/include/plasma -I$(OPENBLAS)/include
LIBS = -L$(PLASMA)/lib -L$(OPENBLAS)/lib -lplasma_core_blas -lplasma -lopenblas -lm \
       -Wl,--disable-new-dtags -Wl,-rpath,$(PLASMA)/lib -Wl,-rpath,$(OPENBLAS)/lib

all: $(BUILD)/kernel_bench

$(BUILD):
	mkdir -p $@

$(BUILD)/kernel_bench: kernel_bench.c Makefile | $(BUILD)
	$(CC) $(CFLAGS) $(INC) $< -o $@ $(LIBS)

clean:
	rm -rf $(BUILD)

.PHONY: all clean
