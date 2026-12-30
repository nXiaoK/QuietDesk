// QuietDesk's private JSON-lines helper for the account kernel bridge.
package main

import (
	"fmt"
	"os"
)

func main() {
	if len(os.Args) > 1 && os.Args[1] == "--account" {
		if err := runAccount(os.Args[2:], os.Stdin, os.Stdout, os.Stderr); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(2)
		}
		return
	}
	fmt.Fprintln(os.Stderr, "usage: QuietDeskAccountHelper --account --state-dir <dir>")
	os.Exit(2)
}
