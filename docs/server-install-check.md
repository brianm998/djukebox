# Checking the server disk image on a clean Mac

Use a Mac, or a new user account, that has never had DJukebox. Download
`DJukebox-Server-<version>.dmg` and `DJukebox-<version>.dmg` from the draft
release **in a browser**, so macOS treats them as downloaded. A phone with the
DJukebox app is needed for step 6. File a ticket for anything that fails.

The install steps are in
[LAUNCH_AGENT.md](../djukebox_server/LAUNCH_AGENT.md). Between steps,
**Uninstall…** in Server Setup removes the server but keeps the database. macOS
remembers permission answers: `tccutil reset All` in Terminal clears them (for
every app in that account), or use another new account.

Version:
macOS version:
Mac (model, Apple silicon or Intel):
Date:

## 1. Opening and installing

- [ ] The app opens with no Gatekeeper warning beyond the normal first-open
      question, and the installed server starts.

Result:

## 2. Music in Documents

- [ ] Note which permission prompts appear (from Server Setup and from the
      server), and the name each one shows.
- [ ] The server starts after **Allow**.

Prompts and names shown:

Result:

## 3. Music on an external drive

- [ ] Same as step 2: the prompts, their names, and the server starts after
      **Allow**.
- [ ] After logging out and in, the server is running and plays from the drive.

Prompts and names shown:

Result:

## 4. Don't Allow

- [ ] Choosing **Don't Allow** gives a clear message.
- [ ] After allowing it in System Settings (Privacy & Security), trying again
      works.

Message shown:

Result:

## 5. Only this Mac

- [ ] The Mac app connects and plays.
- [ ] A phone on the same network does not find the server.

Result:

## 6. Other devices on my network

- [ ] A phone finds the server, pairs and plays.
- [ ] The same with the macOS firewall on (System Settings, Network, Firewall).
      Note any prompt.

Result, firewall off:

Result, firewall on:

## 7. Updating over an existing install

With some play history and a paired phone, update using a newer disk image (or
the same one again).

- [ ] The play history is still there.
- [ ] The phone still works without pairing again.

Result:

## 8. Uninstalling

- [ ] The server stops and does not come back after logging out and in.
- [ ] The database
      (`~/Library/Application Support/DJukebox/db.sqlite`) and the music are
      still there.

Result:
