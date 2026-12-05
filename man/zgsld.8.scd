ZGSLD(8) "https://github.com/ashametrine/zgsld"

# NAME

zgsld - display manager daemon

# SYNOPSIS

*zgsld* [_options_]

# DESCRIPTION

A display manager daemon that runs a configured greeter and starts the requested
user session.

# OPTIONS

*-c*, *--config* _path_
	Read the TOML configuration from _path_.

*--vt* _vt_
	Override the configured virtual terminal. Accepts a VT number, *current*, or
	*unmanaged*.

*-h*, *--help*
	Print usage information and exit.

*-v*, *--version*
	Print the version and build features, then exit.

# FILES

_/etc/zgsld/zgsld.toml_
	Default configuration file.
