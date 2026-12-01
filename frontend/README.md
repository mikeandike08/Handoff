# Handoff frontend

React + Vite UI for Handoff. It talks only to the documented API in the root README.

## Running

Requires Node 18 or newer, and the Handoff backend running on the same machine.

    cd frontend
    npm install
    npm run dev

Then open http://localhost:5173.

The UI calls `/api/...` on its own origin, and the Vite dev server forwards those calls to the backend.
By default that's `http://localhost:8080`. Point it somewhere else with `HANDOFF_API`:

    HANDOFF_API=http://localhost:8081 npm run dev

### Two instances on one machine

Start two backends as described in the root README (for example on 8080 and 8081), then one UI per backend,
each on its own port:

    HANDOFF_API=http://localhost:8080 npm run dev -- --port 5173
    HANDOFF_API=http://localhost:8081 npm run dev -- --port 5174

Open both pages side by side to send from one and receive on the other.

## Building

    npm run build

The output goes to `frontend/dist/`.

## Screens

- **Receive** (default): this device's alias and `#number`. Incoming offers show an Accept/Decline prompt,
  then live progress, then a "Transfer complete" screen (the saved file name, or the received text with a
  Copy button) until you press Close. Offers are picked up even while you're on the Send screen; the
  Receive tab shows a dot when something needs your attention.
- **Send**: choose a **File** or write **Text** (Folder comes in v1.5), then click a nearby device and confirm.
  The device's row shows "Waiting for … to accept", then for files "Preparing…" while the browser uploads
  the file to this computer's backend, then the live progress bar, then **Done**. If it's declined, expires
  or fails, the bar turns red and the **i** button shows why. Empty files, files over 10 GB and text over
  1 MB are caught before anything is sent. The device list refreshes every few seconds, or with **Refresh**.

If the backend isn't running, the page says so and reconnects on its own once it's back.
