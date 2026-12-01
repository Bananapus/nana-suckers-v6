// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IBridge} from "@arbitrum/nitro-contracts/src/bridge/IBridge.sol";
import {IInbox} from "@arbitrum/nitro-contracts/src/bridge/IInbox.sol";
import {IOutbox} from "@arbitrum/nitro-contracts/src/bridge/IOutbox.sol";
import {AddressAliasHelper} from "@arbitrum/nitro-contracts/src/libraries/AddressAliasHelper.sol";
import {ArbSys} from "@arbitrum/nitro-contracts/src/precompiles/ArbSys.sol";
import {IJBDirectory} from "@bananapus/core-v6/src/interfaces/IJBDirectory.sol";
import {IJBPermissions} from "@bananapus/core-v6/src/interfaces/IJBPermissions.sol";
import {IJBTokens} from "@bananapus/core-v6/src/interfaces/IJBTokens.sol";
import {JBConstants} from "@bananapus/core-v6/src/libraries/JBConstants.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {JBSucker} from "./JBSucker.sol";
import {JBArbitrumSuckerDeployer} from "./deployers/JBArbitrumSuckerDeployer.sol";
import {IJBSuckerRegistry} from "./interfaces/IJBSuckerRegistry.sol";
import {JBLayer} from "./enums/JBLayer.sol";
import {IArbGatewayRouter} from "./interfaces/IArbGatewayRouter.sol";
import {IArbL1GatewayRouter} from "./interfaces/IArbL1GatewayRouter.sol";
import {IArbL2GatewayRouter} from "./interfaces/IArbL2GatewayRouter.sol";
import {IL1ArbitrumGateway} from "./interfaces/IL1ArbitrumGateway.sol";
import {IJBArbitrumSucker} from "./interfaces/IJBArbitrumSucker.sol";
import {ARBChains} from "./libraries/ARBChains.sol";
import {JBAccountingSnapshot} from "./structs/JBAccountingSnapshot.sol";
import {JBMessageRoot} from "./structs/JBMessageRoot.sol";
import {JBRemoteToken} from "./structs/JBRemoteToken.sol";
import {JBTokenMapping} from "./structs/JBTokenMapping.sol";

/// @notice A `JBSucker` implementation that bridges Juicebox project tokens and terminal-token funds between Ethereum
/// L1 and Arbitrum L2 using the native Arbitrum Inbox/Outbox (for messages) and Gateway Router (for ERC-20 transfers).
/// Deploys on both layers — L1 instances create retryable tickets, L2 instances call `ArbSys` for L2-to-L1 messages.
contract JBArbitrumSucker is JBSucker, IJBArbitrumSucker {
    //*********************************************************************//
    // --------------------------- custom errors ------------------------- //
    //*********************************************************************//

    /// @notice Thrown when the provided transport payment is insufficient to cover the cost of the Arbitrum retryable
    /// ticket.
    error JBArbitrumSucker_NotEnoughGas(uint256 payment, uint256 cost);

    /// @notice Thrown when an Arbitrum L1->L2 ERC-20 token mapping specifies a zero `minGas`, which would cause
    /// retryable tickets to fail auto-redemption and expire after 7 days.
    error JBArbitrumSucker_ZeroMinGas();

    //*********************************************************************//
    // --------------- public immutable stored properties ---------------- //
    //*********************************************************************//

    /// @notice The inbox used to send messages between the local and remote sucker.
    IInbox public immutable override ARBINBOX;

    /// @notice The gateway router for the specific chain
    IArbGatewayRouter public immutable override GATEWAYROUTER;

    /// @notice The layer that this contract is on.
    JBLayer public immutable override LAYER;

    //*********************************************************************//
    // ---------------------------- constructor -------------------------- //
    //*********************************************************************//

    /// @param directory A contract storing directories of terminals and controllers for each project.
    /// @param permissions A contract storing permissions.
    /// @param tokens A contract that manages token minting and burning.
    constructor(
        JBArbitrumSuckerDeployer deployer,
        IJBDirectory directory,
        IJBPermissions permissions,
        IJBTokens tokens,
        uint256 feeProjectId,
        IJBSuckerRegistry registry,
        address trustedForwarder
    )
        JBSucker(directory, permissions, tokens, feeProjectId, registry, trustedForwarder)
    {
        GATEWAYROUTER = JBArbitrumSuckerDeployer(deployer).arbGatewayRouter();
        ARBINBOX = JBArbitrumSuckerDeployer(deployer).arbInbox();
        LAYER = JBArbitrumSuckerDeployer(deployer).arbLayer();
    }

    //*********************************************************************//
    // ------------------------- public views ---------------------------- //
    //*********************************************************************//

    /// @notice Returns the chain on which the peer is located.
    /// @return chainId of the peer.
    function peerChainId() public view virtual override returns (uint256) {
        uint256 chainId = block.chainid;
        if (chainId == ARBChains.ETH_CHAINID) return ARBChains.ARB_CHAINID;
        if (chainId == ARBChains.ARB_CHAINID) return ARBChains.ETH_CHAINID;
        if (chainId == ARBChains.ETH_SEP_CHAINID) return ARBChains.ARB_SEP_CHAINID;
        if (chainId == ARBChains.ARB_SEP_CHAINID) return ARBChains.ETH_SEP_CHAINID;
        return 0;
    }

    //*********************************************************************//
    // --------------------- internal transactions ----------------------- //
    //*********************************************************************//

    /// @notice Approves the Arbitrum gateway to spend `amount` of `approvalToken`.
    /// @param approvalToken The ERC-20 token to approve.
    /// @param gatewayLookupToken The token key used by the gateway router to resolve the spender.
    /// @param amount The amount to approve.
    /// @return gateway The gateway that was approved.
    function _approveGateway(
        address approvalToken,
        address gatewayLookupToken,
        uint256 amount
    )
        internal
        returns (address gateway)
    {
        gateway = GATEWAYROUTER.getGateway(gatewayLookupToken);
        SafeERC20.forceApprove({token: IERC20(approvalToken), spender: gateway, value: amount});
    }

    /// @notice Helper to create the retryable ticket, avoiding stack-too-deep.
    /// @param gasLimit The destination L2 gas to provision, scaled to the message's gossip bundle.
    /// @param refundRecipient The L2 address to receive excess fee refunds (defaults to `_msgSender()` when zero).
    function _createRetryableTicket(
        uint256 callTransportCost,
        uint256 nativeValue,
        uint256 maxSubmissionCost,
        uint256 maxFeePerGas,
        uint256 gasLimit,
        bytes memory data,
        address refundRecipient
    )
        internal
    {
        address peerAddress = _peerAddress();
        ARBINBOX.unsafeCreateRetryableTicket{value: callTransportCost + nativeValue}({
            to: peerAddress,
            l2CallValue: nativeValue,
            maxSubmissionCost: maxSubmissionCost,
            excessFeeRefundAddress: refundRecipient == address(0) ? _msgSender() : refundRecipient,
            callValueRefundAddress: peerAddress,
            gasLimit: gasLimit,
            maxFeePerGas: maxFeePerGas,
            data: data
        });
    }

    /// @notice Uses the L1/L2 message bridge to send accounting data over the bridge to the peer.
    /// @param transportPayment The amount of `msg.value` that is going to get paid for sending this message.
    /// @param snapshot The accounting snapshot to send to the remote peer.
    /// @param messagingGasLimit The caller-supplied L2 destination gas limit (ignored on L2->L1 where ArbSys does not
    /// take a destination gas limit).
    // forge-lint: disable-next-line(mixed-case-function)
    function _sendAccountingSnapshotOverAMB(
        uint256 transportPayment,
        JBAccountingSnapshot memory snapshot,
        uint256 messagingGasLimit
    )
        internal
        override
    {
        // Build the calldata that will be sent to the peer. This calls `JBSucker.fromRemoteAccounting` remotely.
        bytes memory data = abi.encodeCall(JBSucker.fromRemoteAccounting, (snapshot));
        JBRemoteToken memory remoteToken;

        // Depending on which layer we are on, send the call to the other layer.
        if (LAYER == JBLayer.L1) {
            // L1→L2 requires transport payment for retryable tickets.
            if (transportPayment == 0) revert JBSucker_ExpectedMsgValue({msgValue: transportPayment});
            _toL2({
                token: JBConstants.NATIVE_TOKEN,
                transportPayment: transportPayment,
                amount: 0,
                data: data,
                remoteToken: remoteToken,
                gasLimit: messagingGasLimit,
                refundRecipient: _msgSender()
            });
        } else {
            // L2→L1 via ArbSys is free and takes no destination gas limit (L1 execution gas is supplied at outbox
            // execution time), so `messagingGasLimit` is intentionally ignored here.
            if (transportPayment != 0) revert JBSucker_UnexpectedMsgValue(transportPayment);
            _toL1({token: JBConstants.NATIVE_TOKEN, amount: 0, data: data, remoteToken: remoteToken});
        }
    }

    /// @notice Uses the L1/L2 gateway to send the root and assets over the bridge to the peer.
    /// @param transportPayment the amount of `msg.value` that is going to get paid for sending this message.
    /// @param token The token to bridge the outbox tree for.
    /// @param remoteToken Information about the remote token to bridge to.
    /// @param messagingGasLimit The caller-supplied L2 destination gas limit (ignored on L2->L1 where ArbSys does not
    /// take a destination gas limit).
    // forge-lint: disable-next-line(mixed-case-function)
    function _sendRootOverAMB(
        uint256 transportPayment,
        uint256,
        address token,
        uint256 amount,
        JBRemoteToken memory remoteToken,
        JBMessageRoot memory message,
        uint256 messagingGasLimit,
        address refundRecipient
    )
        internal
        override
    {
        // Build the calldata that will be send to the peer. This will call `JBSucker.fromRemote` on the remote peer.
        bytes memory data = abi.encodeCall(JBSucker.fromRemote, (message));

        // Depending on which layer we are on, send the call to the other layer.
        if (LAYER == JBLayer.L1) {
            // L1→L2 requires transport payment for retryable tickets.
            if (transportPayment == 0) revert JBSucker_ExpectedMsgValue({msgValue: transportPayment});
            _toL2({
                token: token,
                transportPayment: transportPayment,
                amount: amount,
                data: data,
                remoteToken: remoteToken,
                gasLimit: messagingGasLimit,
                refundRecipient: refundRecipient
            });
        } else {
            // L2→L1 via ArbSys is free and takes no destination gas limit (L1 execution gas is supplied at outbox
            // execution time), so `messagingGasLimit` is intentionally ignored here.
            if (transportPayment != 0) revert JBSucker_UnexpectedMsgValue(transportPayment);
            _toL1({token: token, amount: amount, data: data, remoteToken: remoteToken});
        }
    }

    /// @notice Bridge the `token` and data to the remote L1 chain.
    /// @dev IMPORTANT — Arbitrum non-atomic bridging limitation:
    /// For ERC-20 transfers, this function performs two independent operations: one for the token bridge
    /// (via the L2 gateway router) and one for the `fromRemote` merkle root message (via `ArbSys.sendTxToL1`).
    /// These are processed independently on L1, with no guaranteed ordering.
    ///
    /// `_handleClaim` calls `_addToBalance` which checks `amountToAddToBalanceOf` (derived from the contract's
    /// actual token balance minus outbox balance). If the tokens have not arrived yet, this check will revert
    /// with `JBSucker_InsufficientBalance`, preventing unbacked token minting.
    /// @param token The token to bridge.
    /// @param amount The amount of tokens to bridge.
    /// @param data The calldata to send to the remote chain. This calls `JBSucker.fromRemote` on the remote peer.
    /// @param remoteToken Information about the remote token to bridged to.
    function _toL1(address token, uint256 amount, bytes memory data, JBRemoteToken memory remoteToken) internal {
        uint256 nativeValue;

        // Cache peer address to avoid redundant calls.
        address peerAddress = _peerAddress();

        // If the token is an ERC-20, bridge it to the peer.
        // If the amount is `0` then we do not need to bridge any ERC20.
        if (token != JBConstants.NATIVE_TOKEN && amount != 0) {
            address gateway = _approveGateway({
                approvalToken: token, gatewayLookupToken: _toAddress(remoteToken.addr), amount: amount
            });

            // Convert bytes32 types to address at the Arbitrum bridge API boundary.
            IArbL2GatewayRouter(address(GATEWAYROUTER))
                .outboundTransfer({
                l1Token: _toAddress(remoteToken.addr), to: peerAddress, amount: amount, data: bytes("")
            });

            SafeERC20.forceApprove({token: IERC20(token), spender: gateway, value: 0});
        } else {
            // Otherwise, the token is the native token, and the amount will be sent as `msg.value`.
            nativeValue = amount;
        }

        // Send the message to the peer with the reclaimed ETH.
        // Address `100` is the ArbSys precompile address.
        ArbSys(address(100)).sendTxToL1{value: nativeValue}({destination: peerAddress, data: data});
    }

    /// @notice Bridge the `token` and data to the remote L2 chain.
    /// @dev IMPORTANT — Arbitrum non-atomic bridging limitation:
    /// For ERC-20 transfers, this function creates two independent retryable tickets: one for the token bridge
    /// (via the gateway router) and one for the `fromRemote` merkle root message (via the inbox).
    /// These tickets are redeemed independently on L2, with no guaranteed ordering.
    ///
    /// `_handleClaim` calls `_addToBalance` which checks `amountToAddToBalanceOf` (derived from the contract's
    /// actual token balance minus outbox balance). If the tokens have not arrived yet, this check will revert
    /// with `JBSucker_InsufficientBalance`, preventing unbacked token minting.
    /// @param token The token to bridge.
    /// @param amount The amount of tokens to bridge.
    /// @param data The calldata to send to the remote chain. This calls `JBSucker.fromRemote` on the remote peer.
    /// @param gasLimit The destination L2 gas to provision, scaled to the message's gossip bundle.
    /// @param refundRecipient The L2 address to receive excess transport fee refunds (defaults to `_msgSender()` when
    /// zero).
    function _toL2(
        address token,
        uint256 transportPayment,
        uint256 amount,
        bytes memory data,
        JBRemoteToken memory remoteToken,
        uint256 gasLimit,
        address refundRecipient
    )
        internal
    {
        if (gasLimit == 0) revert JBSucker_ZeroMessagingGasLimit();

        if (refundRecipient == address(0)) refundRecipient = _msgSender();
        uint256 nativeValue;
        uint256 callTransportCost;
        uint256 maxSubmissionCost;

        {
            maxSubmissionCost =
                ARBINBOX.calculateRetryableSubmissionFee({dataLength: data.length, baseFee: block.basefee});

            // Tracks the cost for the call to the remote peer. Scaled to the bundle so a larger mesh's accounting
            // store does not run out of gas on the destination.
            callTransportCost = maxSubmissionCost + (gasLimit * block.basefee);
        }

        // If the token is an ERC-20, bridge it to the peer.
        // If the amount is `0` then we do not need to bridge any ERC20.
        if (token != JBConstants.NATIVE_TOKEN && amount != 0) {
            callTransportCost = _bridgeERC20ToL2({
                token: token,
                amount: amount,
                minGas: remoteToken.minGas,
                transportPayment: transportPayment,
                callTransportCost: callTransportCost,
                refundRecipient: refundRecipient
            });
        } else {
            // Ensure we bridge enough for gas costs on L2 side
            if (transportPayment < callTransportCost) {
                revert JBArbitrumSucker_NotEnoughGas({payment: transportPayment, cost: callTransportCost});
            }

            // If the token is the native token then we only need to do a single call.
            // So it should use all of the transportPayment.
            callTransportCost = transportPayment;

            // Otherwise, the token is the native token, and the amount will be sent as `msg.value`.
            nativeValue = amount;
        }

        // Create the retryable ticket containing the merkleRoot.
        // We call unsafe as we do not want the refund address to be aliased to L2.
        // The above check is the same check that makes it `safeCreateRetryableTicket`.

        // Convert bytes32 peer to address at the Arbitrum inbox API boundary.
        _createRetryableTicket({
            callTransportCost: callTransportCost,
            nativeValue: nativeValue,
            maxSubmissionCost: maxSubmissionCost,
            maxFeePerGas: block.basefee,
            gasLimit: gasLimit,
            data: data,
            refundRecipient: refundRecipient
        });
    }

    /// @notice Bridges an ERC-20 from L1 to L2 via the Arbitrum gateway router and splits excess transport payment
    /// evenly between the token ticket and the root message ticket.
    /// @param token The L1 ERC-20 token to bridge.
    /// @param amount The amount of tokens to bridge.
    /// @param minGas The minimum L2 gas limit for the ERC-20 retryable ticket.
    /// @param transportPayment The total ETH supplied by the caller for both retryable tickets.
    /// @param callTransportCost The base transport cost required for the root message ticket.
    /// @param refundRecipient The L2 address to receive excess transport fee refunds.
    /// @return updatedCallTransportCost The root message transport cost including its share of any excess payment.
    function _bridgeERC20ToL2(
        address token,
        uint256 amount,
        uint256 minGas,
        uint256 transportPayment,
        uint256 callTransportCost,
        address refundRecipient
    )
        private
        returns (uint256 updatedCallTransportCost)
    {
        // Get the exact calldata length the gateway will create for the retryable ticket.
        // The Arbitrum Inbox validates maxSubmissionCost against this actual payload, not the user data.
        address gateway = GATEWAYROUTER.getGateway(token);
        uint256 outboundCalldataLength =
            IL1ArbitrumGateway(gateway)
        .getOutboundCalldata({
            token: token, from: address(this), to: _peerAddress(), amount: amount, data: bytes("")
        }).length;
        uint256 maxSubmissionCostERC20 =
            ARBINBOX.calculateRetryableSubmissionFee({dataLength: outboundCalldataLength, baseFee: block.basefee});
        uint256 tokenTransportCost = maxSubmissionCostERC20 + (minGas * block.basefee);

        // Ensure we bridge enough for gas costs on L2 side
        if (transportPayment < callTransportCost + tokenTransportCost) {
            revert JBArbitrumSucker_NotEnoughGas({
                payment: transportPayment, cost: callTransportCost + tokenTransportCost
            });
        }

        // The amount of left over transportPayment will be split over the two calls.
        uint256 transportPaymentRemainder = (transportPayment - callTransportCost - tokenTransportCost) / 2;
        tokenTransportCost += transportPaymentRemainder;
        updatedCallTransportCost = callTransportCost + transportPaymentRemainder;

        // Approve the tokens to be bridged.
        _approveGateway({approvalToken: token, gatewayLookupToken: token, amount: amount});

        // Perform the ERC-20 bridge transfer. Convert bytes32 peer to address at the Arbitrum bridge API boundary.
        IArbL1GatewayRouter(address(GATEWAYROUTER)).outboundTransferCustomRefund{value: tokenTransportCost}({
            token: token,
            refundTo: refundRecipient,
            to: _peerAddress(),
            amount: amount,
            maxGas: minGas,
            gasPriceBid: block.basefee,
            data: bytes(abi.encode(maxSubmissionCostERC20, bytes("")))
        });

        SafeERC20.forceApprove({token: IERC20(token), spender: gateway, value: 0});
    }

    //*********************************************************************//
    // ------------------------ internal views --------------------------- //
    //*********************************************************************//

    /// @notice Checks if the `sender` (`_msgSender()`) is a valid representative of the remote peer.
    /// @param sender The message's sender.
    /// @return valid A flag if the sender is a valid representative of the remote peer.
    function _isRemotePeer(address sender) internal view override returns (bool) {
        // Convert the bytes32 peer to an address for comparison with EVM bridge contracts.
        address peerAddress = _peerAddress();

        // If we are the L1 peer,
        if (LAYER == JBLayer.L1) {
            IBridge bridge = ARBINBOX.bridge();
            // Check that the sender is the bridge and that the outbox has our peer as the sender.
            return sender == address(bridge) && peerAddress == IOutbox(bridge.activeOutbox()).l2ToL1Sender();
        }

        // If we are the L2 peer, check using the `AddressAliasHelper`.
        return sender == AddressAliasHelper.applyL1ToL2Alias(peerAddress);
    }

    /// @notice Validate an Arbitrum token mapping, requiring non-zero `minGas` for L1->L2 ERC-20 mappings.
    /// @param map The token mapping to validate.
    function _validateTokenMapping(JBTokenMapping calldata map) internal view virtual override {
        super._validateTokenMapping(map);

        // On Arbitrum L1->L2, ERC-20 transfers create a separate retryable ticket whose L2 gas limit is
        // `remoteToken.minGas`. A zero `minGas` causes every ERC-20 retryable ticket to fail auto-redemption and
        // expire after 7 days. Disable mappings (`remoteToken == bytes32(0)`) do not enable new transfers.
        if (
            LAYER == JBLayer.L1 && map.localToken != JBConstants.NATIVE_TOKEN && map.remoteToken != bytes32(0)
                && map.minGas == 0
        ) {
            revert JBArbitrumSucker_ZeroMinGas();
        }
    }
}
