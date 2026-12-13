# Control a Solana token on Ethereum from Solana

Three contracts that let a Solana issuer keep control of its token on Ethereum through the bridge.

- `SolanaIssuanceGateway.sol` is the Solana Issuance Gateway. It runs on Rubicon. It locks the issuer's Solana token in its own escrow and sends issue, freeze, unfreeze, pause, resume and recover messages (only the issuer's Solana wallet can make it send), and it releases the token from the escrow when a holder returns it.
- `EthereumController.sol` is the Ethereum Controller. It runs on Ethereum. It creates your ERC-20 and is its only minter, burner, freezer and pauser. It obeys the Gateway only, each message at most once.
- `ControlledERC20.sol` is your ERC-20, the token the Controller creates: OpenZeppelin `ERC20` with one transfer rule that follows the holder's state and the pause.

`MirrorInterfaces.sol` holds the Rome calls and the bridge call these contracts make. The Rome precompile addresses come from [`../../interface.sol`](../../interface.sol). The contracts compile for the Shanghai EVM, which `hardhat.config.ts` sets for these files.

These are unaudited examples to adapt. Do not deploy them as they are. The how-to explains each step, what your own contracts must do, and the token requirements the code cannot check: [docs.rome.builders/apps-on-rome/solgate/issuers-solana](https://docs.rome.builders/apps-on-rome/solgate/issuers-solana).

## Deploying the Gateway

Deploy `SolanaIssuanceGateway` through the Rome CREATE2 deployer, not with a plain contract creation. The deployer is a deterministic deployment proxy: one transaction to it, whose call data is the 32-byte salt, then the creation code, then the ABI-encoded constructor arguments (`bridge`, `ethNetwork`, `ownerKey`). The owner is an argument, so it is the key you name, not the account that sends the deploy: that account holds no power. `ownerKey` is your Solana wallet's public key as 32 bytes, and the owner is its Rome address, the last 20 bytes of `keccak256(ownerKey)`. The salt is the mint id: one owner with two tokens gets two addresses. The new contract lands at `keccak256(0xff ++ deployer ++ salt ++ keccak256(creation code ++ arguments))[12..32]`: compute it before you send, then read back its code, `BRIDGE`, `ETH_NETWORK`, `OWNER_KEY` and `OWNER`. The same deploy sent again is refused.

The deployer is at the same address on Hadrian and on Rubicon: `0x074de773b42d9274a2dbbe422d2e226d820bcf3f`. To check it, read the code at that address on the network you use: its `keccak256` must be `0x2fa86add0aed31f33a762c9d88e807c475bd51d0f52bd0955754b2608f7e4989`.

## Setup order

1. Deploy the Gateway as above.
2. Call `useMint(mint)` from the owner. It reads the token from Solana, refuses what the Gateway cannot carry, and creates the escrow.
   If the mint's new accounts are born frozen (Default Account State = Frozen), the token's freeze authority thaws the Gateway's escrow once, after `useMint` and before the first issue.
3. Read `escrow()` and `signer()` from the Gateway.
4. Your wallet's associated token account for the mint must exist, hold the balance you intend to issue from, and be thawed (state byte 1). A balance in any other account cannot be locked. On a default-frozen mint, the freeze authority thaws it before it holds the token.
5. Deploy the Controller on Ethereum (a plain deployment) with `bridge`, `romeNetwork`, `gateway`, `gatewayKey` (the Gateway's `signer()`), `escrowKey` (the Gateway's `escrow()`), `mintDecimals`, the name and symbol of your ERC-20, `tokenDecimals` and `open`.
6. Read back, before `setReceiver`:
   - on the Controller: `BRIDGE`, `ROME_NETWORK` (31 on Rubicon; the contract does not check it), `GATEWAY`, `GATEWAY_KEY`, `ESCROW_KEY`, `MINT_DECIMALS`, `SCALE` and `TOKEN`;
   - on the ERC-20: `open()` (the transfer policy is fixed for good), `controller()`, `decimals()`, the name and the symbol;
   - on the Gateway: `mint()`, `splProgram()`, `decimals()`, `issuerAta()` and the escrow address, which you also derive yourself.

   Stop on any mismatch. A wrong value cannot be fixed later.
7. Call `setReceiver(controller)` once from the owner, and read back `receiver()`.
8. Approve the Gateway to take your token, once: an SPL `ApproveChecked` on your associated token account, with the delegate set to the Gateway's `signer()` and the amount set to the planned issuance.

The how-to page covers the gas step, holder approval, the check before the first issue and the token rules.

## Tests

`npx hardhat test solidity` runs the Solidity tests in `test/` (the fuzz runs are set in `hardhat.config.ts`).
