CC := clang
SBC := third_party/libsbc/encoder
SBC_SRC := $(wildcard $(SBC)/srce/*.c)
CFLAGS := -O2 -Wall -Wextra -fobjc-arc -I$(SBC)/include
FRAMEWORKS := -framework Foundation -framework IOKit -framework CoreAudio

ds4-bt: src/ds4-bt.m $(SBC_SRC)
	$(CC) $(CFLAGS) $^ -o $@ $(FRAMEWORKS) -lm

test: ds4-bt
	./ds4-bt selftest

clean:
	rm -f ds4-bt

.PHONY: test clean
