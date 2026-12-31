CC ?= cc
CFLAGS = -Wall -Wextra -O2
SOURCES = $(wildcard src/*.c)
OBJECTS = $(SOURCES:src/%.c=build/%.o)

.PHONY: all test install clean

all: test

hello: $(OBJECTS) ## Links the program
	$(CC) $(OBJECTS) -o $@

build/%.o: src/%.c src/greet.h
	@mkdir -p build
	$(CC) $(CFLAGS) -c $< -o $@

test: hello ## Looks at what the program says
	./hello you | grep -q 'Hello, you!'

install: test
	install -d $(DESTDIR)/usr/local/bin
	install hello $(DESTDIR)/usr/local/bin

clean:
	rm -rf build hello
