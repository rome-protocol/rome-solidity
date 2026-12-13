# Issuer example contracts

Two contracts that let an Ethereum issuer run a Token-2022 token on Solana through the bridge and keep control of it.

- `IssuanceGateway.sol` runs on Ethereum. It locks the issuer's ERC-20, sends mint, freeze, thaw, pause, resume and recover messages (only its owner can make it send), and releases the ERC-20 when a holder returns the token.
- `SolanaController.sol` runs on Rome. It holds every Solana authority of the token as its PDA and obeys the Issuance Gateway only, each message at most once, and never an older message over a newer one for the same holder or the token.

`IBridge.sol` is the one bridge call both contracts use. The Rome precompile interfaces come from [`../../interface.sol`](../../interface.sol). The contracts compile for the Shanghai EVM, which `hardhat.config.ts` sets for these two files.

These are unaudited examples to adapt. Do not deploy them as they are. The how-to explains each step, what your own contracts must do, and the mint requirements the code cannot check: [docs.rome.builders/apps-on-rome/solgate/issuers](https://docs.rome.builders/apps-on-rome/solgate/issuers).

## Deploying the Solana Controller

Deploy `SolanaController` through the Rome CREATE2 deployer, not with a plain contract creation. The deployer is a deterministic deployment proxy: one transaction to it, whose call data is the 32-byte salt, then the creation code, then the ABI-encoded constructor arguments (`bridge`, `originNetwork`, `originAddress`, `tokenProgram`, `mintDecimals`, `owner`). The owner is an argument, so it is the address you name, not the deployer. The salt is `keccak256(abi.encodePacked(originNetwork, originAddress))`. The new contract lands at `keccak256(0xff ++ deployer ++ salt ++ keccak256(creation code ++ arguments))[12..32]`: compute it before you send, then read back its code, `BRIDGE`, `ORIGIN_NETWORK`, `ORIGIN_ADDRESS` and `OWNER`. The same deploy sent again is refused. The deployer is at the same address on Hadrian and on Rubicon: `0x074de773b42d9274a2dbbe422d2e226d820bcf3f`. To check it, read the code at that address on the network you use: its `keccak256` must be `0x2fa86add0aed31f33a762c9d88e807c475bd51d0f52bd0955754b2608f7e4989`.

Tests: `npx hardhat test nodejs tests/examples/issuer.test.ts`.
