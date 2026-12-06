### Claude notes:

Admiral works end to end: 472 server checks and 76 real-browser checks pass on PostgreSQL, MariaDB and MySQL, and all three themes look right. Now checking security edges, then writing the README and packaging.

Admiral is built and working: a single Nim 2 binary for PostgreSQL, MariaDB and MySQL, with Radiance and my choice of Alchemist bundled inside the project.

```sh
unzip admiral.zip && cd admiral
nim c -d:release -o:admiral src/admiral.nim
./admiral --port:8082
```

Then open http://127.0.0.1:8082.

**What's in it**
- Your seven feature groups are covered, including saved connections (without passwords), cell editing, an SQL editor with highlighting, autocomplete, formatting and history, import and export, backup and restore, users and privileges, and views, routines and triggers.
- It has light, dark and dusk themes, plus an automatic mode that follows the system.
- Other options include `--password`, `--read-only`, `--host`, `--server:NAME=URL`, `--allow-server` and `--theme`. `./admiral --help` lists them all.

**Testing**
A clean build from the zip passed 472 server checks and 76 browser checks, with no browser errors, against real PostgreSQL, MariaDB and MySQL servers. The browser walkthrough doesn't click through every control, and nobody independent has reviewed the code or its security.

**Limits to know before real use**
- It runs on Linux only. Use dbeaver for Windows and Mac.
- It listens only on your own machine by default. To serve others, set a password and put nginx or Caddy in front for HTTPS; the README has an example.
- `--read-only` blocks ordinary changes, but a powerful database account can still cause side effects through database functions. For a hard guarantee, connect with a read-only account.
- Its backups don't include users, grants or ownership. For disaster recovery, use `pg_dump` or `mariadb-dump`.
- MySQL and MariaDB can't rename a database, so Admiral moves the tables to a new one. It refuses if the database has views, routines, triggers or events.
- I added one function, `queryRaw`, to the bundled copy of Radiance so that a `?` in SQL you type isn't treated as a parameter. Your standalone Radiance is unchanged.

A good next step would be an independent security review before you expose it beyond your own machine.