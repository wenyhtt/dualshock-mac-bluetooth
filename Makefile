CC := clang
SBC := third_party/libsbc/encoder
SBC_SRC := $(wildcard $(SBC)/srce/*.c)
SBC_DECODER := third_party/libsbc/decoder
SBC_DECODER_SRC := $(wildcard $(SBC_DECODER)/srce/*.c)
CFLAGS := -O2 -Wall -Wextra -fobjc-arc -I$(SBC)/include -I$(SBC_DECODER)/include
FRAMEWORKS := -framework Foundation -framework IOKit -framework CoreAudio

ds4-bt: src/ds4-bt.m src/ds4-mic.c src/ds4-mic.h $(SBC_SRC) $(SBC_DECODER_SRC)
	$(CC) $(CFLAGS) $(filter %.c %.m,$^) -o $@ $(FRAMEWORKS) -lm

test: ds4-bt
	./ds4-bt selftest

clean:
	rm -f ds4-bt

.PHONY: test clean
