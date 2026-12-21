# MoonHub Server

The MoonHub Web, Git-over-SSH/HTTPS, administration and pipeline server module.
The remote collaboration CLI is maintained separately in `moonhub`.

Build and run the server from the workspace root with `moon -C moonhub_server`.
Database initialization files remain in the top-level `db/` directory because they
are deployment data shared with container packaging and recovery tools.
