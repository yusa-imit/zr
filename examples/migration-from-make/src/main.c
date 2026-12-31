#include <stdio.h>

#include "greet.h"

int main(int argc, char **argv) {
    printf("%s, %s!\n", greeting(), argc > 1 ? argv[1] : "world");
    return 0;
}
