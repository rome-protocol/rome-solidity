/**
 * Issuer examples (IssuanceGateway, SolanaController) on the simulated EVM.
 * The bridge and the Rome precompiles are test mocks (contracts/examples/issuer/test).
 */
import { describe, it, before, beforeEach } from "node:test";
import assert from "node:assert/strict";
import hardhat from "hardhat";
import { encodeAbiParameters, encodePacked, getContractAddress, keccak256, toHex, concatHex } from "viem";

const HELPER = "0xff00000000000000000000000000000000000009" as const;
const CPI = "0xff00000000000000000000000000000000000008" as const;
const SYSTEM = "0xff00000000000000000000000000000000000007" as const;

const ROME_NETWORK = 74;
const SOURCE_NETWORK = 0;
const TOKEN_PROGRAM = ("0x" + "22".repeat(32)) as `0x${string}`;
const MINT = ("0x" + "33".repeat(32)) as `0x${string}`;
const HOLDER = ("0x" + "44".repeat(32)) as `0x${string}`;
const OTHER_HOLDER = ("0x" + "55".repeat(32)) as `0x${string}`;
const ADDR = (n: number) => ("0x" + n.toString(16).padStart(40, "0")) as `0x${string}`;
const pad32 = (a: `0x${string}`) => ("0x" + a.slice(2).padStart(64, "0")) as `0x${string}`;

/// The CREATE2 deployer used on Rome: Arachnid's deterministic-deployment-proxy. The test deploys the same init code on the Hardhat network as a stand-in.
/// Call data: a 32-byte salt, then the init code. It runs CREATE2 with the call value, reverts when that fails, and returns the new address as 20 raw bytes.
const DEPLOYER_INIT_CODE =
  "0x604580600e600039806000f350fe7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3" as const;
const DEPLOYER_RUNTIME_KECCAK = "0x2fa86add0aed31f33a762c9d88e807c475bd51d0f52bd0955754b2608f7e4989";

const OP = { MINT: 5, THAW_MINT: 6, FREEZE: 7, THAW: 8, PAUSE: 9, RESUME: 10, RECOVER: 11 };

function message(op: number, amount: bigint, other: `0x${string}`, nonce: bigint, ref: `0x${string}` = "0x") {
  return encodeAbiParameters(
    [{ type: "uint8" }, { type: "uint64" }, { type: "bytes32" }, { type: "bytes" }, { type: "uint64" }],
    [op, amount, other, ref, nonce],
  );
}

function returnMessage(recipient: `0x${string}`, amount: bigint, nonce: bigint) {
  return encodeAbiParameters([{ type: "address" }, { type: "uint64" }, { type: "uint64" }], [recipient, amount, nonce]);
}

/** SPL mint account data: this authority as mint and freeze authority, the given supply and decimals. */
function mintData(authority: `0x${string}`, supply: bigint, decimals: number) {
  const b = Buffer.alloc(82);
  b.writeUInt32LE(1, 0);
  Buffer.from(authority.slice(2), "hex").copy(b, 4);
  b.writeBigUInt64LE(supply, 36);
  b[44] = decimals;
  b[45] = 1;
  b.writeUInt32LE(1, 46);
  Buffer.from(authority.slice(2), "hex").copy(b, 50);
  return ("0x" + b.toString("hex")) as `0x${string}`;
}

async function reverts(p: Promise<unknown>, name: string) {
  await assert.rejects(p, (e: any) => String(e?.message ?? e).includes(name), `expected revert ${name}`);
}

describe("issuer examples", () => {
  let conn: any;
  let viem: any;
  let deployer: `0x${string}`;
  let helper: any;
  let cpi: any;

  before(async () => {
    conn = await hardhat.network.connect();
    viem = conn.viem;
    deployer = (await viem.getWalletClients())[0].account.address;
    const proto = await viem.deployContract("IssuerPrecompileMock");
    const code = await (await viem.getPublicClient()).getCode({ address: proto.address });
    for (const a of [HELPER, CPI, SYSTEM]) {
      await conn.provider.request({ method: "hardhat_setCode", params: [a, code] });
    }
    helper = await viem.getContractAt("IssuerPrecompileMock", HELPER);
    cpi = await viem.getContractAt("IssuerPrecompileMock", CPI);
  });

  describe("IssuanceGateway", () => {
    let bridge: any;
    let erc20: any;
    let gateway: any;
    const CONTROLLER = ADDR(0xc0ffee);
    const RECIPIENT = ADDR(0xabc);

    beforeEach(async () => {
      bridge = await viem.deployContract("MockIssuerBridge");
      erc20 = await viem.deployContract("MockIssuerToken", [18]);
      // 18-decimal ERC-20, 6-decimal mint: SCALE = 10 ** 12
      gateway = await viem.deployContract("IssuanceGateway", [bridge.address, ROME_NETWORK, erc20.address, 6]);
      await erc20.write.mint([deployer, 10n ** 24n]);
      await erc20.write.approve([gateway.address, 10n ** 24n]);
    });

    it("fixes SCALE at construction and refuses a token with fewer decimals than the mint", async () => {
      assert.equal(await gateway.read.SCALE(), 10n ** 12n);
      const low = await viem.deployContract("MockIssuerToken", [4]);
      await reverts(viem.deployContract("IssuanceGateway", [bridge.address, ROME_NETWORK, low.address, 6]), "DecimalsBelowMint");
    });

    it("sets the controller once", async () => {
      await gateway.write.setReceiver([CONTROLLER]);
      await reverts(gateway.write.setReceiver([ADDR(1)]), "ReceiverAlreadySet");
      assert.equal((await gateway.read.receiver()).toLowerCase(), CONTROLLER);
    });

    it("issues only to an approved holder, with a reference of at most 32 bytes, and only once the controller is set", async () => {
      await reverts(gateway.write.issue([HOLDER, 5n, "0x", false]), "NotApproved");
      await gateway.write.setApproved([HOLDER, true]);
      await reverts(gateway.write.issue([HOLDER, 5n, "0x", false]), "NoReceiver");
      await gateway.write.setReceiver([CONTROLLER]);
      await reverts(gateway.write.issue([HOLDER, 5n, toHex("x".repeat(33)), false]), "ReferenceTooLong");
    });

    it("locks amount * SCALE and sends a numbered mint message", async () => {
      await gateway.write.setReceiver([CONTROLLER]);
      await gateway.write.setApproved([HOLDER, true]);
      await gateway.write.issue([HOLDER, 5n, "0x", true]);
      assert.equal(await erc20.read.balanceOf([gateway.address]), 5n * 10n ** 12n);
      assert.equal(await bridge.read.sentCount(), 1n);
      const [network, destination, data] = await bridge.read.sentAt([0n]);
      assert.equal(network, ROME_NETWORK);
      assert.equal(destination.toLowerCase(), CONTROLLER);
      assert.equal(data, message(OP.THAW_MINT, 5n, HOLDER, 1n));
      await gateway.write.reissue([HOLDER, 2n, "0x", false]);
      const [, , second] = await bridge.read.sentAt([1n]);
      assert.equal(second, message(OP.MINT, 2n, HOLDER, 2n));
      assert.equal(await erc20.read.balanceOf([gateway.address]), 5n * 10n ** 12n, "reissue locks nothing");
    });

    it("sends only the control ops 7 to 11", async () => {
      await gateway.write.setReceiver([CONTROLLER]);
      await reverts(gateway.write.control([6, HOLDER, 0n]), "UnknownControl");
      await reverts(gateway.write.control([12, HOLDER, 0n]), "UnknownControl");
      await gateway.write.control([OP.FREEZE, HOLDER, 0n]);
      assert.equal(await bridge.read.sentCount(), 1n);
    });

    it("lets only the owner send", async () => {
      const other = (await viem.getWalletClients())[1].account;
      await reverts(gateway.write.setApproved([HOLDER, true], { account: other }), "NotOwner");
      await reverts(gateway.write.control([OP.FREEZE, HOLDER, 0n], { account: other }), "NotOwner");
    });

    it("releases on a return once per nonce, from the controller on the Rome network only", async () => {
      await gateway.write.setReceiver([CONTROLLER]);
      await erc20.write.mint([gateway.address, 10n ** 18n]);
      const data = returnMessage(RECIPIENT, 3n, 1n);
      await reverts(gateway.write.onMessageReceived([CONTROLLER, ROME_NETWORK, data]), "NotBridge");
      await reverts(bridge.write.deliver([gateway.address, ADDR(9), ROME_NETWORK, data]), "WrongOrigin");
      await reverts(bridge.write.deliver([gateway.address, CONTROLLER, SOURCE_NETWORK, data]), "WrongOrigin");
      await bridge.write.deliver([gateway.address, CONTROLLER, ROME_NETWORK, data]);
      assert.equal(await erc20.read.balanceOf([RECIPIENT]), 3n * 10n ** 12n);
      await reverts(bridge.write.deliver([gateway.address, CONTROLLER, ROME_NETWORK, data]), "AlreadyReleased");
    });

    it("records a refused release as owed and pays it when the token accepts the recipient", async () => {
      await gateway.write.setReceiver([CONTROLLER]);
      await erc20.write.mint([gateway.address, 10n ** 18n]);
      await erc20.write.setBlocked([RECIPIENT, true]);
      await bridge.write.deliver([gateway.address, CONTROLLER, ROME_NETWORK, returnMessage(RECIPIENT, 4n, 1n)]);
      assert.equal(await gateway.read.released([1n]), true, "the nonce is spent");
      assert.equal(await gateway.read.owed([RECIPIENT]), 4n);
      assert.equal(await erc20.read.balanceOf([RECIPIENT]), 0n);

      await conn.provider.request({ method: "hardhat_impersonateAccount", params: [RECIPIENT] });
      await conn.provider.request({ method: "hardhat_setBalance", params: [RECIPIENT, "0xde0b6b3a7640000"] });
      await reverts(gateway.write.withdrawOwed({ account: RECIPIENT }), "TransferFailed");
      assert.equal(await gateway.read.owed([RECIPIENT]), 4n, "a refusal keeps the debt");
      await erc20.write.setBlocked([RECIPIENT, false]);
      await gateway.write.withdrawOwed({ account: RECIPIENT });
      assert.equal(await erc20.read.balanceOf([RECIPIENT]), 4n * 10n ** 12n);
      assert.equal(await gateway.read.owed([RECIPIENT]), 0n);
      await reverts(gateway.write.withdrawOwed({ account: RECIPIENT }), "NothingOwed");
    });
  });

  describe("SolanaController", () => {
    let bridge: any;
    let controller: any;
    const GATEWAY = ADDR(0x6a7e);
    let self: `0x${string}`;

    const deliver = (data: `0x${string}`, origin = GATEWAY, network = SOURCE_NETWORK) =>
      bridge.write.deliver([controller.address, origin, network, data]);
    const tag = async (i: number) => {
      const [, data] = await cpi.read.callAt([BigInt(i)]);
      return Number.parseInt(data.slice(2, 4), 16);
    };

    beforeEach(async () => {
      await cpi.write.reset();
      await helper.write.reset();
      bridge = await viem.deployContract("MockIssuerBridge");
      controller = await viem.deployContract("SolanaController", [bridge.address, SOURCE_NETWORK, GATEWAY, TOKEN_PROGRAM, 6, deployer]);
      self = pad32(controller.address);
      await cpi.write.setAccount([MINT, TOKEN_PROGRAM, mintData(self, 0n, 6)]);
    });

    it("sets the mint once, and only from a fresh mint this controller's PDA controls", async () => {
      const other = ("0x" + "66".repeat(32)) as `0x${string}`;
      await reverts(controller.write.useMint([other]), "MintNotOwnedByTokenProgram");
      await cpi.write.setAccount([other, TOKEN_PROGRAM, mintData(self, 1n, 6)]);
      await reverts(controller.write.useMint([other]), "MintSupplyNotZero");
      await cpi.write.setAccount([other, TOKEN_PROGRAM, mintData(self, 0n, 9)]);
      await reverts(controller.write.useMint([other]), "MintDecimalsDiffer");
      await cpi.write.setAccount([other, TOKEN_PROGRAM, mintData(pad32(ADDR(7)), 0n, 6)]);
      await reverts(controller.write.useMint([other]), "MintAuthorityNotPda");
      await controller.write.useMint([MINT]);
      assert.equal(await controller.read.mint(), MINT);
      await reverts(controller.write.useMint([MINT]), "MintAlreadySet");
    });

    it("funds the PDA for the owner only", async () => {
      await controller.write.fund([1000n]);
      assert.equal(await helper.read.swapped(), 1000n);
      const other = (await viem.getWalletClients())[1].account;
      await reverts(controller.write.fund([1n], { account: other }), "NotOwner");
    });

    describe("with the mint set", () => {
      beforeEach(async () => {
        await controller.write.useMint([MINT]);
      });

      it("obeys only the gateway through the bridge", async () => {
        const data = message(OP.FREEZE, 0n, HOLDER, 1n);
        await reverts(controller.write.onMessageReceived([GATEWAY, SOURCE_NETWORK, data]), "NotBridge");
        await reverts(deliver(data, ADDR(1)), "WrongOrigin");
        await reverts(deliver(data, GATEWAY, ROME_NETWORK), "WrongOrigin");
      });

      it("creates the account then mints for op 5, and thaws between them for op 6", async () => {
        await deliver(message(OP.MINT, 10n, HOLDER, 1n));
        assert.equal(await cpi.read.callCount(), 2n);
        assert.equal(await tag(1), 7);
        await cpi.write.reset();
        await deliver(message(OP.THAW_MINT, 10n, OTHER_HOLDER, 2n));
        assert.equal(await cpi.read.callCount(), 3n);
        assert.deepEqual([await tag(1), await tag(2)], [11, 7]);
      });

      it("recovers by thaw, burn, freeze in one message", async () => {
        await deliver(message(OP.RECOVER, 10n, HOLDER, 1n));
        assert.deepEqual([await tag(0), await tag(1), await tag(2)], [11, 8, 10]);
      });

      it("runs a nonce once", async () => {
        await deliver(message(OP.MINT, 1n, HOLDER, 1n));
        await reverts(deliver(message(OP.MINT, 1n, HOLDER, 1n)), "AlreadyProcessed");
        assert.equal(await controller.read.processed([1n]), true);
        assert.equal(await controller.read.processed([2n]), false);
      });

      it("refuses a message older than the last applied for its holder, and orders pause apart from holders", async () => {
        await deliver(message(OP.FREEZE, 0n, HOLDER, 5n));
        await reverts(deliver(message(OP.THAW, 0n, HOLDER, 3n)), "StaleMessage");
        assert.equal(await controller.read.lastApplied([HOLDER]), 5n);
        assert.equal(await controller.read.processed([3n]), false, "a refused message is not consumed");
        await deliver(message(OP.THAW, 0n, OTHER_HOLDER, 3n));
        await deliver(message(OP.PAUSE, 0n, ("0x" + "00".repeat(32)) as `0x${string}`, 6n));
        await reverts(deliver(message(OP.RESUME, 0n, ("0x" + "00".repeat(32)) as `0x${string}`, 4n)), "StaleMessage");
        assert.equal(await controller.read.lastPauseApplied(), 6n);
      });

      it("does not order op 5", async () => {
        await deliver(message(OP.MINT, 1n, HOLDER, 9n));
        await deliver(message(OP.MINT, 1n, HOLDER, 4n));
      });

      it("refuses an unknown op and a reference over 32 bytes", async () => {
        await reverts(deliver(message(12, 0n, HOLDER, 1n)), "UnknownOp");
        await reverts(deliver(message(OP.MINT, 1n, HOLDER, 1n, toHex("x".repeat(33)))), "ReferenceTooLong");
      });

      it("lets only the holder's own Rome account return, and never to a zero recipient or the gateway", async () => {
        const holderAccount = ("0x" + keccak256(HOLDER).slice(26)) as `0x${string}`;
        await reverts(controller.write.returnToEthereum([HOLDER, 1n, ADDR(1)]), "NotHolder");
        await conn.provider.request({ method: "hardhat_impersonateAccount", params: [holderAccount] });
        await conn.provider.request({ method: "hardhat_setBalance", params: [holderAccount, "0xde0b6b3a7640000"] });
        await reverts(controller.write.returnToEthereum([HOLDER, 0n, ADDR(1)], { account: holderAccount }), "ZeroAmount");
        await reverts(controller.write.returnToEthereum([HOLDER, 1n, ADDR(0)], { account: holderAccount }), "ZeroRecipient");
        await reverts(controller.write.returnToEthereum([HOLDER, 1n, GATEWAY], { account: holderAccount }), "BadRecipient");
        await controller.write.returnToEthereum([HOLDER, 7n, ADDR(1)], { account: holderAccount });
        assert.equal(await tag(0), 8, "burns first");
        const [network, destination, data] = await bridge.read.sentAt([0n]);
        assert.equal(network, SOURCE_NETWORK);
        assert.equal(destination.toLowerCase(), GATEWAY);
        assert.equal(data, returnMessage(ADDR(1), 7n, 1n));
      });
    });
  });

  describe("SolanaController through a CREATE2 deployer", () => {
    let create2: `0x${string}`;
    let bridge: any;
    let controllerArtifact: any;
    const GATEWAY = ADDR(0x6a7e);
    const SALT = keccak256(encodePacked(["uint32", "address"], [SOURCE_NETWORK, GATEWAY]));
    const OWNER_A = ADDR(0xa11ce);
    const OWNER_B = ADDR(0xb0b);

    const initCode = (owner: `0x${string}`) =>
      concatHex([
        controllerArtifact.bytecode,
        encodeAbiParameters(
          [{ type: "address" }, { type: "uint32" }, { type: "address" }, { type: "bytes32" }, { type: "uint8" }, { type: "address" }],
          [bridge.address, SOURCE_NETWORK, GATEWAY, TOKEN_PROGRAM, 6, owner],
        ),
      ]);
    const predicted = (owner: `0x${string}`) =>
      getContractAddress({ opcode: "CREATE2", from: create2, salt: SALT, bytecode: initCode(owner) });
    const callData = (owner: `0x${string}`) => concatHex([SALT, initCode(owner)]);
    const codeAt = async (a: `0x${string}`) => (await (await viem.getPublicClient()).getCode({ address: a })) ?? "0x";
    const deployThrough = async (owner: `0x${string}`) => {
      const wallet = (await viem.getWalletClients())[0];
      const hash = await wallet.sendTransaction({ to: create2, data: callData(owner), gas: 12_000_000n });
      const receipt = await (await viem.getPublicClient()).waitForTransactionReceipt({ hash });
      assert.equal(receipt.status, "success");
    };

    before(async () => {
      controllerArtifact = await hardhat.artifacts.readArtifact("SolanaController");
      const wallet = (await viem.getWalletClients())[0];
      const hash = await wallet.sendTransaction({ data: DEPLOYER_INIT_CODE });
      const receipt = await (await viem.getPublicClient()).waitForTransactionReceipt({ hash });
      create2 = receipt.contractAddress as `0x${string}`;
      assert.equal(keccak256(await codeAt(create2)), DEPLOYER_RUNTIME_KECCAK, "the stand-in is the deployer's runtime");
    });

    beforeEach(async () => {
      bridge = await viem.deployContract("MockIssuerBridge");
    });

    it("lands at the CREATE2 address of the deployer, the salt and the init code", async () => {
      const want = predicted(OWNER_A);
      assert.equal(await codeAt(want), "0x");
      const ret = await (await viem.getPublicClient()).call({ to: create2, data: callData(OWNER_A) });
      assert.equal(ret.data, want.toLowerCase(), "the deployer returns the address as 20 raw bytes");
      await deployThrough(OWNER_A);
      assert.notEqual(await codeAt(want), "0x");
      const controller = await viem.getContractAt("SolanaController", want);
      assert.equal((await controller.read.BRIDGE()).toLowerCase(), bridge.address.toLowerCase());
      assert.equal((await controller.read.ORIGIN_ADDRESS()).toLowerCase(), GATEWAY);
      assert.equal(await controller.read.ORIGIN_NETWORK(), SOURCE_NETWORK);
    });

    it("has the owner it was given, not the deployer", async () => {
      await deployThrough(OWNER_B);
      const controller = await viem.getContractAt("SolanaController", predicted(OWNER_B));
      assert.equal((await controller.read.OWNER()).toLowerCase(), OWNER_B);
      assert.notEqual((await controller.read.OWNER()).toLowerCase(), create2.toLowerCase());
      await reverts(controller.write.fund([1n]), "NotOwner");
    });

    it("refuses the same deploy again", async () => {
      const wallet = (await viem.getWalletClients())[0];
      const salt = keccak256(toHex("again"));
      const data = concatHex([salt, initCode(OWNER_A)]);
      await wallet.sendTransaction({ to: create2, data, gas: 12_000_000n });
      await assert.rejects(wallet.sendTransaction({ to: create2, data, gas: 12_000_000n }));
    });

    it("gives another address for another owner", async () => {
      assert.notEqual(predicted(OWNER_A), predicted(OWNER_B));
    });

    it("refuses a zero owner", async () => {
      await reverts(
        viem.deployContract("SolanaController", [bridge.address, SOURCE_NETWORK, GATEWAY, TOKEN_PROGRAM, 6, ADDR(0)]),
        "ZeroOwner",
      );
    });
  });
});
