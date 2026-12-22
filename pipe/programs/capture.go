// SPDX-License-Identifier: GPL-2.0
// capture N SIZE COMMAND ARG...: exec.Command(...).Output(), N times, how Go programs get
// at what a child prints. COMMAND prints SIZE bytes (0: any number). For usecase.sh.
package main

import (
	"fmt"
	"os"
	"os/exec"
	"strconv"
)

func main() {
	if len(os.Args) < 4 {
		fmt.Fprintln(os.Stderr, "usage: capture N SIZE COMMAND ARG...")
		os.Exit(1)
	}
	n, _ := strconv.Atoi(os.Args[1])
	size, _ := strconv.Atoi(os.Args[2])
	for i := 0; i < n; i++ {
		out, err := exec.Command(os.Args[3], os.Args[4:]...).Output()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		if size != 0 && len(out) != size {
			fmt.Fprintf(os.Stderr, "%d bytes instead of %d\n", len(out), size)
			os.Exit(1)
		}
	}
}
