// oglaunch — the launcher (../../launcher) as its own program, for use
// without a bar.
//
//   oglaunch             open it; it exits when the launcher closes
//   oglaunch msg quit    close it from outside
package oglaunch

import "core:os"

import "../../launcher"
import "../../shell"

main :: proc() {
	os.exit(shell.run({
		app_id    = "oglaunch",
		font      = "sans-serif",
		font_size = 14,
		setup     = proc() {
			launcher.init({closed = shell.quit})
			launcher.toggle()
		},
	}))
}
