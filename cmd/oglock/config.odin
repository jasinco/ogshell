package main

// The configuration, as code: rebuild after changing it (./build.sh oglock).

import mu "vendor:microui"

Config :: struct {
	font:           string, // fontconfig pattern
	wallpaper:      string, // PNG or SVG, "" = plain colour; ~ is your home
	dim:            mu.Color, // painted over the wallpaper, so that text can be read
	clock_24h:      bool,
	show_battery:   bool,
	// PAM services (/etc/pam.d); the first that exists checks the password
	pam_services:   []string,

	bg:             mu.Color, // without a wallpaper, and until it is loaded
	field:          mu.Color,
	text, dim_text: mu.Color,
	accent:         mu.Color,
	warning, error: mu.Color,
}

config := Config {
	font         = "CommitMonoAlt1,Symbols Nerd Font",
	wallpaper    = "~/Pictures/Wallpapers/macOS-Montere22.png",
	dim          = {0x0d, 0x0f, 0x14, 40}, // raise it for a bright wallpaper
	clock_24h    = true,
	show_battery = true,
	pam_services = {"oglock", "swaylock", "system-auth", "login"},

	bg       = {0x14, 0x17, 0x1d, 255},
	field    = {0x14, 0x17, 0x1d, 215},
	text     = {0xE6, 0xE9, 0xE7, 255},
	dim_text = {0xB4, 0xB9, 0xB7, 255},
	accent   = {0x7F, 0xB4, 0xCA, 255},
	warning  = {0xDC, 0xA5, 0x61, 255},
	error    = {0xE4, 0x68, 0x76, 255},
}
