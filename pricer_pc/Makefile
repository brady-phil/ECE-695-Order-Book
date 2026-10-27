# pricer_float matches the MicroBlaze (single precision); pricer_double is the PC reference.
SRC = main.cpp american.cpp binomialOptions_gold.cpp
CHAIN_DIR = ../software/orderbook/src
CXXFLAGS = -O2 -Wall -I$(CHAIN_DIR)

all: pricer_float pricer_double

pricer_float: $(SRC) *.h $(CHAIN_DIR)/chain.h
	g++ $(CXXFLAGS) -o $@ $(SRC) -lm

pricer_double: $(SRC) *.h $(CHAIN_DIR)/chain.h
	g++ $(CXXFLAGS) -DDOUBLE_PRECISION -o $@ $(SRC) -lm

clean:
	rm -f pricer_float pricer_double
