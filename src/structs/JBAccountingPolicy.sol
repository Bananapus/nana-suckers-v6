// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Per-project policy governing how `JBSuckerRegistry` filters, validates, and seals cross-chain accounting
/// reads.
/// @custom:member maxSnapshotAge Maximum age in seconds allowed for a selected peer-chain snapshot before aggregate
/// accounting views revert. Zero disables staleness enforcement.
/// @custom:member enforceRequiredChains Whether aggregate accounting views only read peer chains in the project's
/// required peer-chain set and revert when any required chain has no qualifying snapshot.
/// @custom:member enforceIngressPaths Whether aggregate accounting views only accept records for `(chainId, sucker)`
/// pairs explicitly enabled in `isAllowedAccountingSuckerOf`.
/// @custom:member trustSetSealed Whether the project's required peer-chain set, ingress-path enforcement flag, and
/// allowed accounting suckers are permanently sealed against further changes.
/// @custom:member stalenessSealed Whether `maxSnapshotAge` is permanently sealed against further changes.
struct JBAccountingPolicy {
    uint48 maxSnapshotAge;
    bool enforceRequiredChains;
    bool enforceIngressPaths;
    bool trustSetSealed;
    bool stalenessSealed;
}
