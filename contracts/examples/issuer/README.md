# Issuer example contracts

Two contracts that let an Ethereum issuer run a Token-2022 token on Solana through the bridge and keep control of it.

- `IssuanceGateway.sol` runs on Ethereum. It locks the issuer's ERC-20, sends mint, freeze, thaw, pause, resume and recover messages (only its owner can make it send), and releases the ERC-20 when a holder returns the token.
- `SolanaController.sol` runs on Rome. It holds every Solana authority of the token as its PDA and obeys the Issuance Gateway only, each message at most once, and never an older message over a newer one for the same holder or the token.

`IBridge.sol` is the one bridge call both contracts use. The Rome precompile interfaces come from [`../../interface.sol`](../../interface.sol). The contracts compile for the Shanghai EVM, which `hardhat.config.ts` sets for these two files.

These are unaudited examples to adapt. Do not deploy them as they are. The how-to explains each step, what your own contracts must do, and the mint requirements the code cannot check: [docs.rome.builders/apps-on-rome/solgate/issuers](https://docs.rome.builders/apps-on-rome/solgate/issuers).

Tests: `npx hardhat test nodejs tests/examples/issuer.test.ts`.
