// SPDX-License-Identifier: MPL-2.0
package main

import (
	"fmt"
	"os"
	"strings"

	"tendpup/internal/config"
	"tendpup/internal/reconcile"
)

var version = "dev"

const usage = "usage: tendpup [--config <path>] sync\n       tendpup version\n"

func main() { os.Exit(run(os.Args[1:])) }

func run(args []string) int {
	var path string
	if len(args) >= 2 && args[0] == "--config" && args[1] != "" && !strings.HasPrefix(args[1], "-") {
		path, args = args[1], args[2:]
	}
	if len(args) == 1 {
		switch args[0] {
		case "sync":
			cfg, err := config.Load(path)
			if err != nil {
				fmt.Fprintln(os.Stderr, "tendpup: config:", err)
				return 2
			}
			if err := reconcile.Sync(cfg, os.Stdout); err != nil {
				fmt.Fprintln(os.Stderr, "sync failed:", err)
				return 1
			}
			return 0
		case "version":
			if path != "" {
				fmt.Fprint(os.Stderr, usage)
				return 2
			}
			fmt.Println("tendpup", version)
			return 0
		case "--help", "-h":
			fmt.Print(usage)
			return 0
		}
	}
	if len(args) == 2 && args[0] == "sync" && (args[1] == "--help" || args[1] == "-h") {
		fmt.Print(usage)
		return 0
	}
	fmt.Fprint(os.Stderr, usage)
	return 2
}
