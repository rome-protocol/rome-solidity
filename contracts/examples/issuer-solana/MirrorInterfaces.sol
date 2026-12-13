// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// The calls the issuer mirror makes, with their selectors (checked against `../../interface.sol`).
// Helper 0xff..09 (legacy track): pda 0x8854a299, ata 0xfeb1c647, mint_info 0xe24bf5d4, create_ata 0x3de2251a, create_ata_for_key 0xd258a69d,
//   transfer_spl(src,to,amount,mint) 0x766b362a (delegate), transfer_spl(to,amount,mint) 0xb6977879 (from the caller's own account). CPI 0xff..08: account_data_at 0x593762e8.

/// @dev The Solana associated token account program id.
bytes32 constant ATA_PROGRAM = 0x8c97258f4e2489f1bb3d1029148e0d830b5a1399daff1084048e7bd8dbe9f859;

/// @dev The Helper precompile's calls a lean receiver makes. Mutating calls run on the legacy track.
interface IHelperLean {
    /// @dev The associated token account of `external_auth(user)` for `mint`: a pure derivation.
    function ata(address user, bytes32 mint) external view returns (bytes32);
    /// @dev CreateIdempotent for `external_auth(user)`; the outer Solana signer pays the rent, charged back as gas.
    function create_ata(address user, bytes32 mint) external;
    /// @dev CreateIdempotent for a raw Solana owner; the outer signer pays. The token program is read from the mint.
    function create_ata_for_key(bytes32 wallet, bytes32 mint) external;
    /// @dev TransferChecked from the caller's PDA account to an existing token account `toAta`.
    function transfer_spl(bytes32 toAta, uint64 amount, bytes32 mint) external;
}

interface ISenderBridge {
    function bridgeMessage(
        uint32 destinationNetwork,
        address destinationAddress,
        bool forceUpdateGlobalExitRoot,
        bytes calldata metadata
    ) external payable;
}

/// @dev The mirror's additions to the lean Helper interface (create_ata, create_ata_for_key, ata and the own-account transfer_spl are IHelperLean's).
interface IMirrorHelper is IHelperLean {
    function pda(address user) external view returns (bytes32);
    /// @dev ARMED facts: hookProgram and feeBps are zero when the extension is absent or inert; `extensions` has bit N set for Token-2022 extension type N.
    function mint_info(bytes32 mint)
        external
        view
        returns (bytes32 tokenProgram, uint8 decimals, bytes32 hookProgram, uint16 feeBps, uint32 extensions);
    /// @dev The delegate form: from `srcAta`, which approved the caller's PDA, to `toAta`.
    function transfer_spl(bytes32 srcAta, bytes32 toAta, uint64 tokens, bytes32 mint) external;
}

interface IMirrorCpiRead {
    function account_data_at(bytes32 pubkey, uint16 offset, uint16 length) external view returns (bytes memory);
}
