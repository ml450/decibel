# Decibel relay

Lets Decibel pair and sync Macs that aren't on the same network. A Cloudflare Worker with a D1 database:
a mailbox of sealed boxes. Everything is encrypted on the Mac before it's sent; the relay only ever holds
ciphertext under hashed names.

## Set up

```
cd relay
npx wrangler login
npx wrangler d1 create decibel-relay     # put the database_id it prints into wrangler.toml
npx wrangler deploy
```

Decibel uses https://decibel-relay.decibel-relay.workers.dev. For another one, set `LocalLink.relayURL` in `Decibel/Data/LocalLink.swift` to the URL `deploy` prints.

## Try it locally

```
npx wrangler dev --local
```
