// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { ReentrancyGuardTransientUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardTransientUpgradeable.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { Vm } from "forge-std/Vm.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { Cashback, ICashModule, SafeData } from "../../src/interfaces/ICashModule.sol";
import { BinSponsor } from "../../scripts/utils/BinSponsor.sol";
import { IPaymentLinkModule } from "../../src/interfaces/IPaymentLinkModule.sol";
import { IPriceProvider } from "../../src/interfaces/IPriceProvider.sol";
import { ModuleBase } from "../../src/modules/ModuleBase.sol";
import { PaymentLinkModule } from "../../src/payment-link/PaymentLinkModule.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { EtherFiSafeErrors } from "../../src/safe/EtherFiSafeErrors.sol";
import { UpgradeableProxy } from "../../src/utils/UpgradeableProxy.sol";
import { PlainToken, SenderTaxToken } from "./PaymentLinkMocks.sol";
import { PaymentLinkModuleTestSetup } from "./PaymentLinkModuleTestSetup.t.sol";

contract PaymentLinkModuleTest is PaymentLinkModuleTestSetup {
    uint256 internal constant AMOUNT = 100e6; // 100 USDC

    uint256 internal originalChainId;

    // ---- initialize / construction ----

    function test_initialize_setsConfig() public view {
        (uint16 feeBps, address receiver) = plm.getFee();
        assertEq(feeBps, FEE_BPS);
        assertEq(receiver, plFeeReceiver);
        assertEq(address(plm.roleRegistry()), address(roleRegistry));
        assertEq(address(plm.cashModule()), address(cashModule));
        assertEq(address(plm.etherFiDataProvider()), address(dataProvider));
        assertEq(plm.MAX_FEE_BPS(), 100);
        assertEq(plm.HUNDRED_PERCENT_IN_BPS(), 10_000);
        assertEq(plm.REQUEST_LINK_SIG(), keccak256("requestLink"));
        assertEq(plm.CANCEL_LINK_SIG(), keccak256("cancelLink"));
        assertFalse(plm.paused());
    }

    function test_initialize_cannotReinitialize() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        plm.initialize(address(roleRegistry), 0, address(0));
    }

    function test_implementation_initializersDisabled() public {
        PaymentLinkModule impl = new PaymentLinkModule(address(dataProvider), address(cashModule));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(address(roleRegistry), 0, address(0));
    }

    function test_constructor_revertsOnZeroOrMismatchedCashModule() public {
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new PaymentLinkModule(address(dataProvider), address(0));

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new PaymentLinkModule(address(dataProvider), makeAddr("notTheCashModule"));

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new PaymentLinkModule(address(0), address(cashModule));
    }

    function test_initialize_validatesInputs() public {
        address impl = address(new PaymentLinkModule(address(dataProvider), address(cashModule)));

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new UUPSProxy(impl, abi.encodeCall(PaymentLinkModule.initialize, (address(0), FEE_BPS, plFeeReceiver)));

        vm.expectRevert(IPaymentLinkModule.FeeTooHigh.selector);
        new UUPSProxy(impl, abi.encodeCall(PaymentLinkModule.initialize, (address(roleRegistry), 101, plFeeReceiver)));

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new UUPSProxy(impl, abi.encodeCall(PaymentLinkModule.initialize, (address(roleRegistry), 1, address(0))));

        // Fee disabled with no receiver is a valid launch configuration.
        PaymentLinkModule inert = PaymentLinkModule(address(new UUPSProxy(impl, abi.encodeCall(PaymentLinkModule.initialize, (address(roleRegistry), 0, address(0))))));
        (uint16 feeBps, address receiver) = inert.getFee();
        assertEq(feeBps, 0);
        assertEq(receiver, address(0));
    }

    function test_rejectsEth() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(plm).call{ value: 1 }("");
        assertFalse(ok);
    }

    // ---- digests ----

    function test_requestLinkDigest_matchesSpecFormula() public {
        (address linkSigner,) = _newLinkKey();
        assertEq(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS), _specRequestDigest(address(plm), address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, 0));

        _request(address(usdc), AMOUNT, linkSigner);
        assertEq(plm.getNonce(address(safe)), 1);
        // The view tracks the current module nonce, not the safe's own nonce.
        assertEq(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS), _specRequestDigest(address(plm), address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, 1));
    }

    function test_cancelLinkDigest_matchesSpecFormula() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);
        assertEq(plm.cancelLinkDigest(linkSigner, 0), _specCancelDigest(address(plm), address(safe), linkSigner, 0, 1));
        assertEq(plm.cancelLinkDigest(linkSigner, AMOUNT), _specCancelDigest(address(plm), address(safe), linkSigner, AMOUNT, 1));
        assertTrue(plm.cancelLinkDigest(linkSigner, 0) != plm.cancelLinkDigest(linkSigner, 1), "minRefund is bound");
    }

    function test_claimDigest_isEip712OverClaimStruct() public {
        bytes32 domain = keccak256(abi.encode(keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"), keccak256("EtherFi PaymentLinkModule"), keccak256("1"), block.chainid, address(plm)));
        assertEq(plm.DOMAIN_SEPARATOR(), domain);

        address linkSigner = makeAddr("someLink");
        bytes32 typeHash = keccak256("Claim(address linkSigner,address recipient,uint256 minAmount)");
        bytes32 structHash = keccak256(abi.encode(typeHash, linkSigner, externalRecipient, AMOUNT));
        assertEq(plm.claimDigest(linkSigner, externalRecipient, AMOUNT), keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        assertEq(plm.CLAIM_TYPEHASH(), typeHash);
        assertTrue(plm.claimDigest(linkSigner, externalRecipient, 0) != plm.claimDigest(linkSigner, externalRecipient, 1), "minAmount is bound");
    }

    // ---- requestLink ----

    function test_requestLink_withDelay_staysRequested() public {
        (address linkSigner,) = _newLinkKey();
        uint256 safeBalBefore = _bal(address(usdc), address(safe));

        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkRequested(address(safe), linkSigner, address(usdc), AMOUNT, FEE_BPS);
        _request(address(usdc), AMOUNT, linkSigner);

        IPaymentLinkModule.Link memory link = plm.getLink(linkSigner);
        assertEq(link.safe, address(safe));
        assertEq(link.token, address(usdc));
        assertEq(link.amount, AMOUNT);
        assertEq(link.feeBps, FEE_BPS);
        assertEq(uint8(link.status), uint8(IPaymentLinkModule.LinkStatus.Requested));
        assertEq(plm.getPendingLink(address(safe)), linkSigner);
        assertEq(plm.getLiabilities(address(usdc)), 0);
        assertEq(plm.getNonce(address(safe)), 1);

        // CashModule holds the hold with this module as recipient; nothing has moved yet.
        SafeData memory data = cashModule.getData(address(safe));
        assertEq(data.pendingWithdrawalRequest.recipient, address(plm));
        assertEq(data.pendingWithdrawalRequest.tokens.length, 1);
        assertEq(data.pendingWithdrawalRequest.tokens[0], address(usdc));
        assertEq(data.pendingWithdrawalRequest.amounts[0], AMOUNT);
        assertEq(_bal(address(usdc), address(safe)), safeBalBefore);
        assertEq(_bal(address(usdc), address(plm)), 0);
    }

    function test_requestLink_zeroDelay_fundsInline() public {
        _setWithdrawalDelay(0);

        (address linkSigner,) = _newLinkKey();
        uint256 safeBalBefore = _bal(address(usdc), address(safe));

        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkRequested(address(safe), linkSigner, address(usdc), AMOUNT, FEE_BPS);
        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkFunded(address(safe), linkSigner, address(usdc), AMOUNT);
        _request(address(usdc), AMOUNT, linkSigner);

        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getPendingLink(address(safe)), address(0));
        assertEq(plm.getLiabilities(address(usdc)), AMOUNT);
        assertEq(_pendingTokensLength(), 0);
        assertEq(_bal(address(usdc), address(plm)), AMOUNT);
        assertEq(_bal(address(usdc), address(safe)), safeBalBefore - AMOUNT);
    }

    /// @dev CashModule's per-module withdrawal delay (master): a zero override funds inline even
    ///      with a non-zero global delay, and a longer override is what `fundLink` waits for.
    function test_requestLink_followsModuleSpecificWithdrawalDelay() public {
        vm.prank(owner);
        cashModule.configureModuleWithdrawalDelay(address(plm), 0, true);
        (address inlineLink,) = _newLinkKey();
        _request(address(usdc), AMOUNT, inlineLink);
        assertEq(uint8(_status(inlineLink)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getLiabilities(address(usdc)), AMOUNT);

        vm.prank(owner);
        cashModule.configureModuleWithdrawalDelay(address(plm), WITHDRAWAL_DELAY * 2, true);
        (address delayedLink,) = _newLinkKey();
        _request(address(usdc), AMOUNT, delayedLink);
        assertEq(uint8(_status(delayedLink)), uint8(IPaymentLinkModule.LinkStatus.Requested));

        vm.warp(block.timestamp + WITHDRAWAL_DELAY + 1); // past the global delay, not the module's
        vm.expectRevert(ICashModule.CannotWithdrawYet.selector);
        plm.fundLink(address(safe));

        vm.warp(block.timestamp + WITHDRAWAL_DELAY);
        plm.fundLink(address(safe));
        assertEq(uint8(_status(delayedLink)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getLiabilities(address(usdc)), 2 * AMOUNT);
    }

    /// @dev A pending request keeps the maturity CashModule stamped at request time, whatever
    ///      happens to the module's delay override afterwards.
    function test_fundLink_usesMaturityFromRequestTime_acrossDelayOverrideChanges() public {
        // Requested under the 1h global delay; a zero override afterwards does not bring it forward.
        (address first,) = _newLinkKey();
        _request(address(usdc), AMOUNT, first);
        vm.prank(owner);
        cashModule.configureModuleWithdrawalDelay(address(plm), 0, true);
        vm.expectRevert(ICashModule.CannotWithdrawYet.selector);
        plm.fundLink(address(safe));
        vm.warp(block.timestamp + WITHDRAWAL_DELAY + 1);
        plm.fundLink(address(safe));
        assertEq(uint8(_status(first)), uint8(IPaymentLinkModule.LinkStatus.Funded));

        // Requested under a 2h override; clearing it afterwards does not shorten it to the 1h global.
        vm.prank(owner);
        cashModule.configureModuleWithdrawalDelay(address(plm), WITHDRAWAL_DELAY * 2, true);
        (address second,) = _newLinkKey();
        _request(address(usdc), AMOUNT, second);
        vm.prank(owner);
        cashModule.configureModuleWithdrawalDelay(address(plm), 0, false);
        vm.warp(block.timestamp + WITHDRAWAL_DELAY + 1);
        vm.expectRevert(ICashModule.CannotWithdrawYet.selector);
        plm.fundLink(address(safe));
        vm.warp(block.timestamp + WITHDRAWAL_DELAY);
        plm.fundLink(address(safe));
        assertEq(uint8(_status(second)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getLiabilities(address(usdc)), 2 * AMOUNT);
    }

    function test_requestLink_revertsOnInvalidInput() public {
        (address linkSigner,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(bytes32(0));

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, address(0), FEE_BPS, _linkSig(address(safe), address(usdc), AMOUNT, address(0), FEE_BPS), signers, sigs);

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.requestLink(address(safe), address(usdc), 0, linkSigner, FEE_BPS, _linkSig(address(usdc), 0, linkSigner), signers, sigs);

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.requestLink(address(safe), address(0), AMOUNT, linkSigner, FEE_BPS, _linkSig(address(0), AMOUNT, linkSigner), signers, sigs);
    }

    function test_requestLink_revertsForNonSafe() public {
        (address linkSigner,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(bytes32(0));
        vm.expectRevert(ModuleBase.OnlyEtherFiSafe.selector);
        plm.requestLink(makeAddr("notASafe"), address(usdc), AMOUNT, linkSigner, FEE_BPS, _linkSig(makeAddr("notASafe"), address(usdc), AMOUNT, linkSigner, FEE_BPS), signers, sigs);
    }

    function test_requestLink_revertsOnFeeMismatch() public {
        (address linkSigner,) = _newLinkKey();
        uint16 staleFee = FEE_BPS + 1;
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, staleFee));
        vm.expectRevert(IPaymentLinkModule.FeeMismatch.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, staleFee, _linkSig(address(safe), address(usdc), AMOUNT, linkSigner, staleFee), signers, sigs);
    }

    function test_requestLink_revertsWhileLinkPending() public {
        (address first,) = _newLinkKey();
        _request(address(usdc), AMOUNT, first);

        (address second,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, second, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.PendingLinkExists.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, second, FEE_BPS, _linkSig(address(usdc), AMOUNT, second), signers, sigs);
    }

    function test_requestLink_revertsWhileCashModuleWithdrawalPending() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e6;
        _requestWithdrawal(tokens, amounts, withdrawRecipient);

        (address linkSigner,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.PendingWithdrawalExists.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, _linkSig(address(usdc), AMOUNT, linkSigner), signers, sigs);
    }

    function test_requestLink_revertsOnInvalidSignatures() public {
        (address linkSigner,) = _newLinkKey();
        bytes32 digest = plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS);
        bytes memory linkSig = _linkSig(address(usdc), AMOUNT, linkSigner);

        // One valid owner signature and one over a different digest: below threshold.
        {
            (address[] memory signers, bytes[] memory sigs) = _ownerSigs(digest);
            (, bytes[] memory wrong) = _ownerSigs(keccak256("something else"));
            sigs[1] = wrong[1];
            vm.expectRevert(IPaymentLinkModule.InvalidSignatures.selector);
            plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, linkSig, signers, sigs);
        }

        // A non-owner signer is rejected by the safe itself.
        (address[] memory badSigners, bytes[] memory badSigs) = _sigs(digest, owner1, owner1Pk, notOwner, notOwnerPk);
        vm.expectRevert(abi.encodeWithSelector(EtherFiSafeErrors.InvalidSigner.selector, 1));
        plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, linkSig, badSigners, badSigs);
    }

    function test_requestLink_signatureBoundToNonce() public {
        (address linkA,) = _newLinkKey();
        (address linkB,) = _newLinkKey();

        // Owners sign B at nonce 0 but A is submitted first and consumes nonce 0.
        (address[] memory signersB, bytes[] memory sigsB) = _ownerSigs(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkB, FEE_BPS));
        _request(address(usdc), AMOUNT, linkA);
        _cancel(linkA);

        vm.expectRevert(IPaymentLinkModule.InvalidSignatures.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, linkB, FEE_BPS, _linkSig(address(usdc), AMOUNT, linkB), signersB, sigsB);
    }

    function test_requestLink_requiresLinkKeySignature() public {
        (address linkSigner, uint256 linkPk) = _newLinkKey();
        bytes32 digest = plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS);
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(digest);

        // Owners who only know the signer address cannot take it: any other key, a malformed
        // signature or no signature fails, even with valid owner signatures.
        (, uint256 otherPk) = _newLinkKey();
        bytes[] memory bad = new bytes[](3);
        bad[0] = _rawSig(otherPk, digest);
        bad[1] = hex"1234";
        bad[2] = "";
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(IPaymentLinkModule.InvalidLinkSignature.selector);
            plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, bad[i], signers, sigs);
        }

        // The rejected attempts reserved nothing and used no nonce: the key holder's request goes through.
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.None));
        assertEq(plm.getNonce(address(safe)), 0);
        vm.prank(relayer);
        plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, _rawSig(linkPk, digest), signers, sigs);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Requested));
        assertEq(plm.getPendingLink(address(safe)), linkSigner);
    }

    function test_requestLink_linkSignatureBoundToRequest() public {
        (address linkSigner, uint256 linkPk) = _newLinkKey();
        bytes32 digest = plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS);
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(digest);
        bytes32 inner = keccak256(abi.encodePacked(keccak256("requestLink"), block.chainid, address(plm), uint256(0), address(safe), abi.encode(address(usdc), AMOUNT, linkSigner, FEE_BPS)));
        assertEq(MessageHashUtils.toEthSignedMessageHash(inner), digest);

        // Signatures by the right key over anything but this request's digest are rejected.
        bytes[] memory wrong = new bytes[](6);
        wrong[0] = _rawSig(linkPk, plm.requestLinkDigest(address(safe), address(usdc), AMOUNT + 1, linkSigner, FEE_BPS));
        wrong[1] = _rawSig(linkPk, _specRequestDigest(address(plm), makeAddr("otherSafe"), address(usdc), AMOUNT, linkSigner, FEE_BPS, 0));
        wrong[2] = _rawSig(linkPk, _specRequestDigest(makeAddr("otherModule"), address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, 0));
        wrong[3] = _rawSig(linkPk, _specRequestDigest(address(plm), address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, 1));
        wrong[4] = _rawSig(linkPk, inner); // no EIP-191 prefix
        wrong[5] = _rawSig(linkPk, MessageHashUtils.toEthSignedMessageHash(digest)); // prefixed twice
        for (uint256 i = 0; i < wrong.length; i++) {
            vm.expectRevert(IPaymentLinkModule.InvalidLinkSignature.selector);
            plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, wrong[i], signers, sigs);
        }

        // personal_sign over the inner hash is the same signature as a raw one over the digest.
        vm.prank(relayer);
        plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, _rawSig(linkPk, digest), signers, sigs);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Requested));
    }

    function test_requestLink_signatureBoundToModule() public {
        PaymentLinkModule other = _deployModule();
        (address linkSigner,) = _newLinkKey();
        // Signed for `other` (same nonce 0, same args) and replayed against `plm`.
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(other.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.InvalidSignatures.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, _linkSig(address(usdc), AMOUNT, linkSigner), signers, sigs);
    }

    function test_requestLink_tombstonesUsedSigners() public {
        // Claimed
        (address claimed, uint256 claimedPk) = _fundedLink(address(usdc), AMOUNT);
        _claim(claimed, claimedPk, externalRecipient);
        _expectSignerUsed(claimed);

        // Cancelled while Funded
        (address cancelledFunded,) = _fundedLink(address(usdc), AMOUNT);
        _cancel(cancelledFunded);
        _expectSignerUsed(cancelledFunded);

        // Cancelled while Requested
        (address cancelledRequested,) = _newLinkKey();
        _request(address(usdc), AMOUNT, cancelledRequested);
        _cancel(cancelledRequested);
        _expectSignerUsed(cancelledRequested);

        // RequestCancelled by an owner withdrawal that pre-empts the link
        (address requestCancelled,) = _newLinkKey();
        _request(address(usdc), AMOUNT, requestCancelled);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e6;
        _requestWithdrawal(tokens, amounts, withdrawRecipient);
        assertEq(uint8(_status(requestCancelled)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
        _cancelWithdrawal(tokens, amounts, withdrawRecipient);
        _expectSignerUsed(requestCancelled);

        // A funded, still-live link is used too.
        (address live,) = _fundedLink(address(usdc), AMOUNT);
        _expectSignerUsed(live);
    }

    function _expectSignerUsed(address linkSigner) internal {
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.LinkSignerUsed.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, _linkSig(address(usdc), AMOUNT, linkSigner), signers, sigs);
    }

    function test_requestLink_falseReturningToken_zeroDelay_revertsUnexpectedOutcome() public {
        _setWithdrawalDelay(0);

        (address linkSigner,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(falseToken), 1 ether, linkSigner, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.UnexpectedWithdrawalOutcome.selector);
        plm.requestLink(address(safe), address(falseToken), 1 ether, linkSigner, FEE_BPS, _linkSig(address(falseToken), 1 ether, linkSigner), signers, sigs);
    }

    function test_requestLink_feeOnTransferToken_zeroDelay_revertsUnexpectedOutcome() public {
        _setWithdrawalDelay(0);

        (address linkSigner,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(fotToken), 1 ether, linkSigner, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.UnexpectedWithdrawalOutcome.selector);
        plm.requestLink(address(safe), address(fotToken), 1 ether, linkSigner, FEE_BPS, _linkSig(address(fotToken), 1 ether, linkSigner), signers, sigs);
    }

    function test_requestLink_revertsForNonWithdrawableToken() public {
        PaymentLinkModuleTestSetupToken unlisted = new PaymentLinkModuleTestSetupToken();
        unlisted.mint(address(safe), 1 ether);
        // Allowed here, so CashModule's withdraw-asset list is what rejects it.
        vm.prank(owner);
        plm.setTokenAllowed(address(unlisted), true);
        (address linkSigner,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(unlisted), 1 ether, linkSigner, FEE_BPS));
        vm.expectRevert(abi.encodeWithSelector(ICashModule.InvalidWithdrawAsset.selector, address(unlisted)));
        plm.requestLink(address(safe), address(unlisted), 1 ether, linkSigner, FEE_BPS, _linkSig(address(unlisted), 1 ether, linkSigner), signers, sigs);
    }

    // ---- token allowlist ----

    function test_requestLink_revertsForTokenNotAllowed() public {
        PlainToken notAllowed = new PlainToken("Not allowed", "NA");
        address[] memory assets = new address[](1);
        assets[0] = address(notAllowed);
        bool[] memory yes = new bool[](1);
        yes[0] = true;
        vm.prank(owner);
        cashModule.configureWithdrawAssets(assets, yes); // withdrawable, but not on the module's list
        notAllowed.mint(address(safe), 1 ether);

        (address linkSigner,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(notAllowed), 1 ether, linkSigner, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.TokenNotAllowed.selector);
        plm.requestLink(address(safe), address(notAllowed), 1 ether, linkSigner, FEE_BPS, _linkSig(address(notAllowed), 1 ether, linkSigner), signers, sigs);

        // Disallowing a launch token blocks new links in it too, and the rejected attempt used nothing up.
        vm.prank(owner);
        plm.setTokenAllowed(address(usdc), false);
        (signers, sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.TokenNotAllowed.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, linkSigner, FEE_BPS, _linkSig(address(usdc), AMOUNT, linkSigner), signers, sigs);
        assertEq(plm.getNonce(address(safe)), 0);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.None));
    }

    function test_setTokenAllowed_adminTimelockOnly_emits_rejectsZero() public {
        address token = makeAddr("someToken");
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        plm.setTokenAllowed(token, true);

        // ADMIN_ROLE alone is not enough.
        address admin = makeAddr("adminOnlyAllowlist");
        vm.prank(owner);
        roleRegistry.grantRole(keccak256("ADMIN_ROLE"), admin);
        vm.prank(admin);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        plm.setTokenAllowed(token, true);

        vm.startPrank(owner);
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.setTokenAllowed(address(0), true);

        assertFalse(plm.isTokenAllowed(token));
        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.TokenAllowedSet(token, true);
        plm.setTokenAllowed(token, true);
        assertTrue(plm.isTokenAllowed(token));

        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.TokenAllowedSet(token, false);
        plm.setTokenAllowed(token, false);
        assertFalse(plm.isTokenAllowed(token));
        vm.stopPrank();
    }

    /// @dev The allowlist gates new requests only: links that already exist keep every exit.
    function test_disallowingToken_doesNotBlockExistingLinks() public {
        (address toClaim, uint256 toClaimPk) = _fundedLink(address(usdc), AMOUNT);
        (address toCancel,) = _fundedLink(address(usdc), AMOUNT);
        (address requested,) = _newLinkKey();
        _request(address(usdc), AMOUNT, requested);

        vm.prank(owner);
        plm.setTokenAllowed(address(usdc), false);

        // A request signed while USDC was allowed still funds.
        _fund();
        assertEq(uint8(_status(requested)), uint8(IPaymentLinkModule.LinkStatus.Funded));

        _claim(toClaim, toClaimPk, externalRecipient);
        assertEq(uint8(_status(toClaim)), uint8(IPaymentLinkModule.LinkStatus.Claimed));

        uint256 safeBefore = _bal(address(usdc), address(safe));
        _cancel(toCancel);
        assertEq(_bal(address(usdc), address(safe)), safeBefore + AMOUNT);

        _cancel(requested);
        assertEq(plm.getLiabilities(address(usdc)), 0);
        assertEq(_bal(address(usdc), address(plm)), 0);
    }

    /// @dev A requested link in a token that was since disallowed still cancels, reconciles and
    ///      takes the CashModule callback.
    function test_disallowingToken_requestedLinkStillCancelsAndReconciles() public {
        (address viaCallback,) = _newLinkKey();
        _request(address(usdc), AMOUNT, viaCallback);
        vm.prank(owner);
        plm.setTokenAllowed(address(usdc), false);

        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e6;
        _requestWithdrawal(tokens, amounts, withdrawRecipient);
        assertEq(uint8(_status(viaCallback)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
        _cancelWithdrawal(tokens, amounts, withdrawRecipient);

        vm.prank(owner);
        plm.setTokenAllowed(address(usdc), true);
        (address viaReconcile,) = _newLinkKey();
        _request(address(usdc), AMOUNT, viaReconcile);
        vm.prank(owner);
        plm.setTokenAllowed(address(usdc), false);
        _setCanRequestWithdraw(false);
        _requestWithdrawal(tokens, amounts, withdrawRecipient);
        plm.reconcile(address(safe));
        assertEq(uint8(_status(viaReconcile)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
        _cancelWithdrawal(tokens, amounts, withdrawRecipient);

        _setCanRequestWithdraw(true);
        vm.prank(owner);
        plm.setTokenAllowed(address(usdc), true);
        (address viaCancel,) = _newLinkKey();
        _request(address(usdc), AMOUNT, viaCancel);
        vm.prank(owner);
        plm.setTokenAllowed(address(usdc), false);
        _cancel(viaCancel);
        assertEq(uint8(_status(viaCancel)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(_pendingTokensLength(), 0);
    }

    // ---- fundLink ----

    function test_fundLink_fundsAfterDelay() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);
        uint256 safeBalBefore = _bal(address(usdc), address(safe));

        vm.expectRevert(ICashModule.CannotWithdrawYet.selector);
        plm.fundLink(address(safe));

        _warpPastDelay();
        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkFunded(address(safe), linkSigner, address(usdc), AMOUNT);
        vm.prank(makeAddr("anyKeeper"));
        plm.fundLink(address(safe));

        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getPendingLink(address(safe)), address(0));
        assertEq(plm.getLiabilities(address(usdc)), AMOUNT);
        assertEq(_bal(address(usdc), address(plm)), AMOUNT);
        assertEq(_bal(address(usdc), address(safe)), safeBalBefore - AMOUNT);
        assertEq(_pendingTokensLength(), 0);
    }

    function test_fundLink_revertsWithoutPendingLink() public {
        vm.expectRevert(IPaymentLinkModule.NoPendingLink.selector);
        plm.fundLink(address(safe));

        (address linkSigner,) = _fundedLink(address(usdc), AMOUNT);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        vm.expectRevert(IPaymentLinkModule.NoPendingLink.selector);
        plm.fundLink(address(safe));
    }

    function test_fundLink_revertsForNonSafe() public {
        vm.expectRevert(ModuleBase.OnlyEtherFiSafe.selector);
        plm.fundLink(makeAddr("notASafe"));
    }

    function test_fundLink_revertsWhenCashModuleRequestNoLongerMatches() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);

        // With the module off CashModule's requester list, an owner withdrawal replaces the hold
        // WITHOUT calling back, so the link is still Requested but the request is someone else's.
        _setCanRequestWithdraw(false);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e6;
        _requestWithdrawal(tokens, amounts, withdrawRecipient);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Requested));

        _warpPastDelay();
        vm.expectRevert(IPaymentLinkModule.CannotFindMatchingWithdrawal.selector);
        plm.fundLink(address(safe));
    }

    function test_fundLink_feeOnTransfer_revertsAndLinkStaysCancellable() public {
        (address linkSigner,) = _newLinkKey();
        uint256 safeBalBefore = _bal(address(fotToken), address(safe));
        _request(address(fotToken), 1 ether, linkSigner);

        _warpPastDelay();
        vm.expectRevert(IPaymentLinkModule.BalanceDeltaMismatch.selector);
        plm.fundLink(address(safe));

        _cancel(linkSigner);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(_pendingTokensLength(), 0);
        assertEq(_bal(address(fotToken), address(safe)), safeBalBefore);
        assertEq(plm.getLiabilities(address(fotToken)), 0);
    }

    function test_fundLink_falseReturningToken_reverts() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(falseToken), 1 ether, linkSigner);

        _warpPastDelay();
        vm.expectRevert(IPaymentLinkModule.BalanceDeltaMismatch.selector);
        plm.fundLink(address(safe));

        _cancel(linkSigner);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(_pendingTokensLength(), 0);
    }

    // ---- claim ----

    function test_claim_toEtherFiSafe_requestFundClaimWithoutFee() public {
        address safe2 = _deploySecondSafe();
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);

        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkClaimed(address(safe), linkSigner, safe2, address(usdc), AMOUNT, 0);
        _claim(linkSigner, linkPk, safe2);

        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Claimed));
        assertEq(_bal(address(usdc), safe2), AMOUNT);
        assertEq(_bal(address(usdc), plFeeReceiver), 0);
        assertEq(_bal(address(usdc), address(plm)), 0);
        assertEq(plm.getLiabilities(address(usdc)), 0);
    }

    function test_claim_toExternal_paysSnapshottedFeeRoundedDown() public {
        uint256 amount = 1_000_001; // 30 bps of this is 3000.003, rounded down to 3000
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), amount);

        uint256 expectedFee = 3000;
        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkClaimed(address(safe), linkSigner, externalRecipient, address(usdc), amount - expectedFee, expectedFee);
        _claim(linkSigner, linkPk, externalRecipient);

        assertEq(_bal(address(usdc), plFeeReceiver), expectedFee);
        assertEq(_bal(address(usdc), externalRecipient), amount - expectedFee);
        assertEq(_bal(address(usdc), address(plm)), 0);
    }

    function test_claim_usesFeeSnapshottedAtRequest() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);

        vm.prank(owner);
        plm.setFee(100, plFeeReceiver);

        _claim(linkSigner, linkPk, externalRecipient);
        assertEq(_bal(address(usdc), plFeeReceiver), AMOUNT * FEE_BPS / 10_000);
    }

    function test_claim_feeWaivedWhenReceiverCleared() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);

        vm.prank(owner);
        plm.setFee(0, address(0));

        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkClaimed(address(safe), linkSigner, externalRecipient, address(usdc), AMOUNT, 0);
        _claim(linkSigner, linkPk, externalRecipient);
        assertEq(_bal(address(usdc), externalRecipient), AMOUNT);
    }

    /// @dev The minimum is checked against the fee owed at execution: a signer who expects the
    ///      waiver is protected while a fee receiver is set, and claims in full once it is cleared.
    function test_claim_minAmountChecksExecutionTimeFeeWaiver() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);
        bytes memory fullAmount = _claimSig(plm, linkPk, linkSigner, externalRecipient, AMOUNT);

        vm.expectRevert(IPaymentLinkModule.PayoutBelowMinimum.selector);
        plm.claim(linkSigner, externalRecipient, AMOUNT, fullAmount);

        vm.prank(owner);
        plm.setFee(0, address(0));
        vm.prank(relayer);
        plm.claim(linkSigner, externalRecipient, AMOUNT, fullAmount);
        assertEq(_bal(address(usdc), externalRecipient), AMOUNT);
    }

    function test_claim_readsLiveFeeReceiver() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);
        address newReceiver = makeAddr("newFeeReceiver");
        vm.prank(owner);
        plm.setFee(FEE_BPS, newReceiver);

        _claim(linkSigner, linkPk, externalRecipient);
        assertEq(_bal(address(usdc), newReceiver), AMOUNT * FEE_BPS / 10_000);
        assertEq(_bal(address(usdc), plFeeReceiver), 0);
    }

    function test_claim_replayWithOtherRecipientReverts() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);
        bytes memory sig = _claimSig(plm, linkPk, linkSigner, externalRecipient);
        vm.expectRevert(IPaymentLinkModule.InvalidClaimSignature.selector);
        plm.claim(linkSigner, makeAddr("attacker"), 0, sig);
    }

    function test_claim_replayWithOtherLinkReverts() public {
        (address linkA, uint256 pkA) = _fundedLink(address(usdc), AMOUNT);
        (address linkB,) = _fundedLink(address(usdc), AMOUNT);

        // A's valid claim signature cannot claim B, and A's key cannot sign for B.
        bytes memory sigForA = _claimSig(plm, pkA, linkA, externalRecipient);
        vm.expectRevert(IPaymentLinkModule.InvalidClaimSignature.selector);
        plm.claim(linkB, externalRecipient, 0, sigForA);

        bytes memory aKeyOverB = _claimSig(plm, pkA, linkB, externalRecipient);
        vm.expectRevert(IPaymentLinkModule.InvalidClaimSignature.selector);
        plm.claim(linkB, externalRecipient, 0, aKeyOverB);
    }

    function test_claim_replayFromOtherChainReverts() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);
        // Kept in storage: via-IR builds (forge coverage --ir-minimum) may otherwise re-read
        // CHAINID after the cheatcode and "restore" the wrong chain.
        originalChainId = block.chainid;
        vm.chainId(originalChainId + 1);
        bytes memory otherChainSig = _claimSig(plm, linkPk, linkSigner, externalRecipient);
        vm.chainId(originalChainId);
        assertEq(block.chainid, originalChainId);

        vm.expectRevert(IPaymentLinkModule.InvalidClaimSignature.selector);
        plm.claim(linkSigner, externalRecipient, 0, otherChainSig);
    }

    function test_claim_replayFromOtherContractReverts() public {
        PaymentLinkModule other = _deployModule();
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);
        bytes memory otherContractSig = _claimSig(other, linkPk, linkSigner, externalRecipient);

        vm.expectRevert(IPaymentLinkModule.InvalidClaimSignature.selector);
        plm.claim(linkSigner, externalRecipient, 0, otherContractSig);
    }

    function test_claim_minAmountIsNetOfFee_andBoundIntoSignature() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);
        uint256 net = AMOUNT - AMOUNT * FEE_BPS / 10_000;

        // One unit above the net payout reverts and leaves the link funded.
        bytes memory tooHigh = _claimSig(plm, linkPk, linkSigner, externalRecipient, net + 1);
        vm.expectRevert(IPaymentLinkModule.PayoutBelowMinimum.selector);
        plm.claim(linkSigner, externalRecipient, net + 1, tooHigh);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Funded));

        // A submitter cannot change the signed minimum.
        bytes memory exact = _claimSig(plm, linkPk, linkSigner, externalRecipient, net);
        vm.expectRevert(IPaymentLinkModule.InvalidClaimSignature.selector);
        plm.claim(linkSigner, externalRecipient, 0, exact);

        // Exactly the net payout passes.
        vm.prank(relayer);
        plm.claim(linkSigner, externalRecipient, net, exact);
        assertEq(_bal(address(usdc), externalRecipient), net);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Claimed));
    }

    function test_claim_malformedSignatureReverts() public {
        (address linkSigner,) = _fundedLink(address(usdc), AMOUNT);
        vm.expectRevert(IPaymentLinkModule.InvalidClaimSignature.selector);
        plm.claim(linkSigner, externalRecipient, 0, hex"1234");
    }

    function test_claim_revertsOnZeroOrSelfRecipient() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);
        bytes memory sig = _claimSig(plm, linkPk, linkSigner, address(0));
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.claim(linkSigner, address(0), 0, sig);

        sig = _claimSig(plm, linkPk, linkSigner, address(plm));
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.claim(linkSigner, address(plm), 0, sig);
    }

    function test_claim_revertsUnlessFunded() public {
        (address unused, uint256 unusedPk) = _newLinkKey();
        bytes memory sig = _claimSig(plm, unusedPk, unused, externalRecipient);
        vm.expectRevert(IPaymentLinkModule.LinkNotClaimable.selector);
        plm.claim(unused, externalRecipient, 0, sig);

        (address requested, uint256 requestedPk) = _newLinkKey();
        _request(address(usdc), AMOUNT, requested);
        sig = _claimSig(plm, requestedPk, requested, externalRecipient);
        vm.expectRevert(IPaymentLinkModule.LinkNotClaimable.selector);
        plm.claim(requested, externalRecipient, 0, sig);
    }

    // ---- claim vs cancel ----

    function test_claimThenCancel_onlyClaimSucceeds() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(linkSigner, 0));

        _claim(linkSigner, linkPk, externalRecipient);

        vm.expectRevert(IPaymentLinkModule.LinkNotCancellable.selector);
        plm.cancel(linkSigner, 0, signers, sigs);
    }

    function test_cancelThenClaim_onlyCancelSucceeds() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), AMOUNT);
        bytes memory claimSig = _claimSig(plm, linkPk, linkSigner, externalRecipient);

        _cancel(linkSigner);

        vm.expectRevert(IPaymentLinkModule.LinkNotClaimable.selector);
        plm.claim(linkSigner, externalRecipient, 0, claimSig);
        assertEq(_bal(address(usdc), externalRecipient), 0);
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_claimOrCancel_exactlyOneWinner(bool claimFirst, uint96 rawAmount) public {
        uint256 amount = bound(rawAmount, 1, 100_000e6);
        uint256 safeBalBefore = _bal(address(usdc), address(safe));
        (address linkSigner, uint256 linkPk) = _fundedLink(address(usdc), amount);
        bytes memory claimSig = _claimSig(plm, linkPk, linkSigner, externalRecipient);
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(linkSigner, 0));

        if (claimFirst) {
            plm.claim(linkSigner, externalRecipient, 0, claimSig);
            vm.expectRevert(IPaymentLinkModule.LinkNotCancellable.selector);
            plm.cancel(linkSigner, 0, signers, sigs);
            assertEq(_bal(address(usdc), externalRecipient) + _bal(address(usdc), plFeeReceiver), amount);
            assertEq(_bal(address(usdc), address(safe)), safeBalBefore - amount);
        } else {
            plm.cancel(linkSigner, 0, signers, sigs);
            vm.expectRevert(IPaymentLinkModule.LinkNotClaimable.selector);
            plm.claim(linkSigner, externalRecipient, 0, claimSig);
            assertEq(_bal(address(usdc), externalRecipient), 0);
            assertEq(_bal(address(usdc), address(safe)), safeBalBefore);
        }
        assertEq(_bal(address(usdc), address(plm)), 0);
        assertEq(plm.getLiabilities(address(usdc)), 0);
    }

    // ---- cancel ----

    function test_cancel_requested_releasesCashModuleHold() public {
        (address linkSigner,) = _newLinkKey();
        uint256 safeBalBefore = _bal(address(usdc), address(safe));
        _request(address(usdc), AMOUNT, linkSigner);

        vm.recordLogs();
        _cancel(linkSigner);

        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(plm.getPendingLink(address(safe)), address(0));
        assertEq(_pendingTokensLength(), 0);
        assertEq(_bal(address(usdc), address(safe)), safeBalBefore);

        // Exactly one LinkCancelled (refund 0) and no LinkRequestCancelled: CashModule's callback no-ops.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 cancelled;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(plm)) continue;
            assertTrue(logs[i].topics[0] != IPaymentLinkModule.LinkRequestCancelled.selector, "callback must no-op");
            if (logs[i].topics[0] == IPaymentLinkModule.LinkCancelled.selector) {
                cancelled++;
                (address token, uint256 refunded) = abi.decode(logs[i].data, (address, uint256));
                assertEq(token, address(usdc));
                assertEq(refunded, 0);
            }
        }
        assertEq(cancelled, 1);
    }

    function test_cancel_funded_refundsSafe() public {
        uint256 safeBalBefore = _bal(address(usdc), address(safe));
        (address linkSigner,) = _fundedLink(address(usdc), AMOUNT);

        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkCancelled(address(safe), linkSigner, address(usdc), AMOUNT);
        _cancel(linkSigner);

        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(plm.getLiabilities(address(usdc)), 0);
        assertEq(_bal(address(usdc), address(safe)), safeBalBefore);
        assertEq(_bal(address(usdc), address(plm)), 0);
        assertEq(_bal(address(usdc), plFeeReceiver), 0);
    }

    function test_cancel_requestedLinkWhoseHoldWasReplaced() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);

        _setCanRequestWithdraw(false);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e6;
        _requestWithdrawal(tokens, amounts, withdrawRecipient);

        // The owners' own withdrawal stays pending; cancelling the link must not touch it.
        _cancel(linkSigner);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        SafeData memory data = cashModule.getData(address(safe));
        assertEq(data.pendingWithdrawalRequest.recipient, withdrawRecipient);
    }

    function test_cancel_worksWhilePaused() public {
        (address funded,) = _fundedLink(address(usdc), AMOUNT);
        (address requested,) = _newLinkKey();
        _request(address(usdc), AMOUNT, requested);

        vm.prank(unpauser);
        plm.pause();

        _cancel(funded);
        _cancel(requested);
        assertEq(uint8(_status(funded)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(uint8(_status(requested)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(_pendingTokensLength(), 0);
    }

    function test_cancel_worksWhileOracleReverts() public {
        (address funded,) = _fundedLink(address(usdc), AMOUNT);
        (address requested,) = _newLinkKey();
        _request(address(usdc), AMOUNT, requested);

        vm.mockCallRevert(address(priceProvider), bytes(""), "ORACLE_DOWN");
        vm.mockCallRevert(usdcUsdOracle, bytes(""), "ORACLE_DOWN");
        vm.mockCallRevert(ethUsdcOracle, bytes(""), "ORACLE_DOWN");
        vm.mockCallRevert(weEthWethOracle, bytes(""), "ORACLE_DOWN");
        // Sanity: pricing really is down.
        vm.expectRevert(bytes("ORACLE_DOWN"));
        IPriceProvider(address(priceProvider)).price(address(usdc));

        _cancel(requested);
        _cancel(funded);
        assertEq(uint8(_status(funded)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(uint8(_status(requested)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
    }

    function test_cancel_afterOwnerChange_newOwnersCanCancelOldCannot() public {
        (address linkSigner,) = _fundedLink(address(usdc), AMOUNT);
        (address newOwner, uint256 newOwnerPk) = makeAddrAndKey("newOwner");

        // Owner 1 is rotated out for a new owner; threshold stays 2 (owners: 2, 3, new).
        address[] memory owners = new address[](2);
        owners[0] = owner1;
        owners[1] = newOwner;
        bool[] memory shouldAdd = new bool[](2);
        shouldAdd[0] = false;
        shouldAdd[1] = true;
        _configureOwners(owners, shouldAdd, 2);

        bytes32 digest = plm.cancelLinkDigest(linkSigner, 0);
        (address[] memory oldSigners, bytes[] memory oldSigs) = _sigs(digest, owner1, owner1Pk, owner2, owner2Pk);
        vm.expectRevert(abi.encodeWithSelector(EtherFiSafeErrors.InvalidSigner.selector, 0));
        plm.cancel(linkSigner, 0, oldSigners, oldSigs);

        (address[] memory newSigners, bytes[] memory newSigs) = _sigs(digest, newOwner, newOwnerPk, owner3, owner3Pk);
        plm.cancel(linkSigner, 0, newSigners, newSigs);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
    }

    function test_cancel_signatureBoundToLinkAndNonce() public {
        (address linkA,) = _fundedLink(address(usdc), AMOUNT);
        (address linkB,) = _fundedLink(address(usdc), AMOUNT);

        (address[] memory signers, bytes[] memory sigsA) = _ownerSigs(plm.cancelLinkDigest(linkA, 0));
        // A's cancel signature cannot cancel B.
        vm.expectRevert(IPaymentLinkModule.InvalidSignatures.selector);
        plm.cancel(linkB, 0, signers, sigsA);

        // The failed attempt reverted, so the nonce is unchanged and A's signature still works once.
        plm.cancel(linkA, 0, signers, sigsA);
        assertEq(uint8(_status(linkA)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
    }

    function test_cancel_revertsOnInvalidSignatures() public {
        (address linkSigner,) = _fundedLink(address(usdc), AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(keccak256("not the cancel digest"));
        vm.expectRevert(IPaymentLinkModule.InvalidSignatures.selector);
        plm.cancel(linkSigner, 0, signers, sigs);
    }

    function test_cancel_revertsUnlessRequestedOrFunded() public {
        (address unused,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(unused, 0));
        vm.expectRevert(IPaymentLinkModule.LinkNotCancellable.selector);
        plm.cancel(unused, 0, signers, sigs);

        (address claimed, uint256 claimedPk) = _fundedLink(address(usdc), AMOUNT);
        _claim(claimed, claimedPk, externalRecipient);
        (signers, sigs) = _ownerSigs(plm.cancelLinkDigest(claimed, 0));
        vm.expectRevert(IPaymentLinkModule.LinkNotCancellable.selector);
        plm.cancel(claimed, 0, signers, sigs);

        (address cancelled,) = _fundedLink(address(usdc), AMOUNT);
        _cancel(cancelled);
        (signers, sigs) = _ownerSigs(plm.cancelLinkDigest(cancelled, 0));
        vm.expectRevert(IPaymentLinkModule.LinkNotCancellable.selector);
        plm.cancel(cancelled, 0, signers, sigs);
    }

    // ---- CashModule callback ----

    function test_cardSpend_cancelsPendingRequest_movesLinkToRequestCancelled() public {
        deal(address(usdc), address(safe), 200e6);
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), 150e6, linkSigner);

        // 100 spent against 200 loose with 150 reserved: CashModule cancels the reservation.
        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkRequestCancelled(address(safe), linkSigner);
        _spendUsdc(100e6);

        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
        assertEq(plm.getPendingLink(address(safe)), address(0));
        assertEq(_pendingTokensLength(), 0);

        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(linkSigner, 0));
        vm.expectRevert(IPaymentLinkModule.LinkNotCancellable.selector);
        plm.cancel(linkSigner, 0, signers, sigs);
        vm.expectRevert(IPaymentLinkModule.NoPendingLink.selector);
        plm.fundLink(address(safe));

        // The safe can create a new link right away.
        (address next,) = _newLinkKey();
        _request(address(usdc), 50e6, next);
        assertEq(plm.getPendingLink(address(safe)), next);
    }

    function test_cardSpend_callbackRunsWhileModulePaused() public {
        deal(address(usdc), address(safe), 200e6);
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), 150e6, linkSigner);

        vm.prank(unpauser);
        plm.pause();

        // A paused module must never block card spending.
        _spendUsdc(100e6);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
    }

    function test_ownerWithdrawalRequest_cancelsPendingLink() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);

        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e6;
        _requestWithdrawal(tokens, amounts, withdrawRecipient);

        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
        assertEq(plm.getPendingLink(address(safe)), address(0));
    }

    function test_cancelBridgeByCashModule_onlyCashModule() public {
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        plm.cancelBridgeByCashModule(address(safe));

        vm.prank(owner);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        plm.cancelBridgeByCashModule(address(safe));
    }

    function test_cancelBridgeByCashModule_noopWithoutRequestedLink() public {
        // Nothing pending.
        vm.prank(address(cashModule));
        plm.cancelBridgeByCashModule(address(safe));

        // A funded link is never touched.
        (address funded,) = _fundedLink(address(usdc), AMOUNT);
        vm.prank(address(cashModule));
        plm.cancelBridgeByCashModule(address(safe));
        assertEq(uint8(_status(funded)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getLiabilities(address(usdc)), AMOUNT);
    }

    // ---- reconcile ----

    function test_reconcile_requestedWithoutMatchingRequest_marksRequestCancelled() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);

        _setCanRequestWithdraw(false);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e6;
        _requestWithdrawal(tokens, amounts, withdrawRecipient);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Requested));

        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkRequestCancelled(address(safe), linkSigner);
        vm.prank(makeAddr("anyKeeper"));
        plm.reconcile(address(safe));

        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
        assertEq(plm.getPendingLink(address(safe)), address(0));
        // The owners' own withdrawal is untouched.
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, withdrawRecipient);
    }

    function test_reconcile_requestedWithMatchingRequest_isNoop() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);

        plm.reconcile(address(safe));
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Requested));
        assertEq(plm.getPendingLink(address(safe)), linkSigner);
    }

    function test_reconcile_fundedAndTerminalLinks_unchanged() public {
        plm.reconcile(address(safe)); // nothing at all

        (address funded,) = _fundedLink(address(usdc), AMOUNT);
        (address claimed, uint256 claimedPk) = _fundedLink(address(usdc), AMOUNT);
        _claim(claimed, claimedPk, externalRecipient);
        (address cancelled,) = _fundedLink(address(usdc), AMOUNT);
        _cancel(cancelled);

        vm.recordLogs();
        plm.reconcile(address(safe));
        assertEq(vm.getRecordedLogs().length, 0);

        assertEq(uint8(_status(funded)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(uint8(_status(claimed)), uint8(IPaymentLinkModule.LinkStatus.Claimed));
        assertEq(uint8(_status(cancelled)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(plm.getLiabilities(address(usdc)), AMOUNT);
    }

    function test_reconcile_worksWhilePaused() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);
        _setCanRequestWithdraw(false);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e6;
        _requestWithdrawal(tokens, amounts, withdrawRecipient);

        vm.prank(unpauser);
        plm.pause();
        plm.reconcile(address(safe));
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
    }

    // ---- governance de-whitelisting and surplus rescue ----

    /// @dev Removing the module from CashModule's requester list lets anyone process a live hold
    ///      into the module without `fundLink`. The funds land as surplus; reconcile marks the link
    ///      RequestCancelled; governance returns them with `rescueSurplus`.
    function test_requesterDeWhitelisted_thirdPartyProcessing_isRecoverableViaRescue() public {
        uint256 safeBalBefore = _bal(address(usdc), address(safe));
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);

        _setCanRequestWithdraw(false);
        _warpPastDelay();
        vm.prank(makeAddr("anyone"));
        cashModule.processWithdrawal(address(safe));

        assertEq(_bal(address(usdc), address(plm)), AMOUNT, "hold processed into the module");
        assertEq(plm.getLiabilities(address(usdc)), 0, "no liability was recorded");
        vm.expectRevert(IPaymentLinkModule.CannotFindMatchingWithdrawal.selector);
        plm.fundLink(address(safe));

        plm.reconcile(address(safe));
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));

        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.SurplusRescued(address(usdc), address(safe), AMOUNT);
        vm.prank(owner);
        plm.rescueSurplus(address(usdc), address(safe), AMOUNT);
        assertEq(_bal(address(usdc), address(safe)), safeBalBefore, "sender made whole");
        assertEq(_bal(address(usdc), address(plm)), 0);
    }

    /// @dev Rescue is bounded by surplus, so when the token is already in a
    ///      shortfall a misprocessed hold first covers the deficit and the sender is only
    ///      partially made whole. Pins that behaviour; the full fix belongs in CashModule.
    function test_requesterDeWhitelisted_inShortfall_misprocessedFundsCoverDeficitFirst() public {
        (address funded, uint256 fundedPk) = _fundedLink(address(shortfallToken), 100 ether);
        (address requested,) = _newLinkKey();
        _request(address(shortfallToken), 100 ether, requested);

        shortfallToken.shrinkBalances(4, 5); // module: 80 held against 100 owed
        _setCanRequestWithdraw(false);
        _warpPastDelay();
        cashModule.processWithdrawal(address(safe)); // the Requested link's 100 lands unrecorded
        plm.reconcile(address(safe));
        assertEq(uint8(_status(requested)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
        assertEq(_bal(address(shortfallToken), address(plm)), 180 ether);
        assertEq(plm.getLiabilities(address(shortfallToken)), 100 ether);

        vm.startPrank(owner);
        vm.expectRevert(IPaymentLinkModule.InsufficientSurplus.selector);
        plm.rescueSurplus(address(shortfallToken), address(safe), 80 ether + 1);
        plm.rescueSurplus(address(shortfallToken), address(safe), 80 ether);
        vm.stopPrank();

        // The funded link now exits in full: 20 of the misprocessed 100 covered its deficit.
        address recipient = _deploySecondSafe();
        _claim(funded, fundedPk, recipient);
        assertEq(_bal(address(shortfallToken), recipient), 100 ether);
        assertEq(_bal(address(shortfallToken), address(plm)), 0);
    }

    /// @dev Removing the module from the DataProvider whitelist makes CashModule refuse the
    ///      module's own cancel, so the owners' `cancel` reverts and the link stays consistent. The
    ///      owners recover by replacing the hold with their own withdrawal, then `reconcile`.
    function test_dataProviderDeWhitelisted_cancelRequestedReverts_ownersRecover() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);

        address[] memory mods = new address[](1);
        mods[0] = address(plm);
        bool[] memory no = new bool[](1);
        vm.prank(owner);
        dataProvider.configureModules(mods, no);

        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(linkSigner, 0));
        vm.expectRevert(ICashModule.ModuleNotWhitelistedOnDataProvider.selector);
        plm.cancel(linkSigner, 0, signers, sigs);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Requested));
        assertEq(plm.getPendingLink(address(safe)), linkSigner);

        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1e6;
        _requestWithdrawal(tokens, amounts, withdrawRecipient);
        plm.reconcile(address(safe));
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.RequestCancelled));
    }

    function test_rescueSurplus_boundedByBalanceAboveLiabilities() public {
        _fundedLink(address(usdc), AMOUNT);
        deal(address(usdc), address(plm), AMOUNT + 5e6); // 5 USDC donated on top of the liability

        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        plm.rescueSurplus(address(usdc), externalRecipient, 1);

        vm.startPrank(owner);
        vm.expectRevert(IPaymentLinkModule.InsufficientSurplus.selector);
        plm.rescueSurplus(address(usdc), externalRecipient, 5e6 + 1);

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.rescueSurplus(address(usdc), address(0), 1);
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.rescueSurplus(address(usdc), address(plm), 1);
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.rescueSurplus(address(usdc), externalRecipient, 0);

        plm.rescueSurplus(address(usdc), externalRecipient, 5e6);
        vm.stopPrank();
        assertEq(_bal(address(usdc), externalRecipient), 5e6);
        assertEq(_bal(address(usdc), address(plm)), plm.getLiabilities(address(usdc)));
    }

    function test_rescueSurplus_refusedInShortfall() public {
        _fundedLink(address(shortfallToken), 100 ether);
        shortfallToken.shrinkBalances(9, 10);
        vm.prank(owner);
        vm.expectRevert(IPaymentLinkModule.InsufficientSurplus.selector);
        plm.rescueSurplus(address(shortfallToken), externalRecipient, 1);
    }

    function test_rescueSurplus_rejectsTransferThatEatsIntoLiabilities() public {
        SenderTaxToken taxed = new SenderTaxToken();
        taxed.mint(address(plm), 1000);
        // A 900 liability leaves 100 of surplus (written to `liabilities[taxed]` directly).
        bytes32 slot = keccak256(abi.encode(address(taxed), uint256(0x72f6ddc7d992479425dc8c9c22860bd7f83946c3315c4ff3de0873cbf7571b00) + 2));
        vm.store(address(plm), slot, bytes32(uint256(900)));
        assertEq(plm.getLiabilities(address(taxed)), 900);

        // Rescuing all 100 would cost the module 101 and dip into the liability.
        vm.prank(owner);
        vm.expectRevert(IPaymentLinkModule.BalanceDeltaMismatch.selector);
        plm.rescueSurplus(address(taxed), externalRecipient, 100);

        vm.prank(owner);
        plm.rescueSurplus(address(taxed), externalRecipient, 99);
        assertGe(_bal(address(taxed), address(plm)), 900);
    }

    // ---- pause ----

    function test_pause_blocksRequestFundClaim() public {
        (address requested,) = _newLinkKey();
        _request(address(usdc), AMOUNT, requested);
        _cancel(requested);
        (address funded, uint256 fundedPk) = _fundedLink(address(usdc), AMOUNT);
        (address pendingLink,) = _newLinkKey();
        _request(address(usdc), AMOUNT, pendingLink);

        vm.prank(unpauser);
        plm.pause();

        (address next,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, next, FEE_BPS));
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, next, FEE_BPS, _linkSig(address(usdc), AMOUNT, next), signers, sigs);

        _warpPastDelay();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        plm.fundLink(address(safe));

        bytes memory claimSig = _claimSig(plm, fundedPk, funded, externalRecipient);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        plm.claim(funded, externalRecipient, 0, claimSig);

        vm.prank(unpauser);
        plm.unpause();
        plm.claim(funded, externalRecipient, 0, claimSig);
        plm.fundLink(address(safe));
        assertEq(uint8(_status(pendingLink)), uint8(IPaymentLinkModule.LinkStatus.Funded));
    }

    function test_pause_onlyPauserRoles() public {
        vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
        plm.pause();
        vm.prank(unpauser);
        plm.pause();
        vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
        plm.unpause();
    }

    // ---- reentrancy ----

    function test_reentrancy_onClaim_reverts() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(reentrantToken), 10 ether);
        address attacker = makeAddr("attacker");
        bytes memory attackerSig = _claimSig(plm, linkPk, linkSigner, attacker);
        reentrantToken.arm(address(plm), abi.encodeCall(PaymentLinkModule.claim, (linkSigner, attacker, 0, attackerSig)), true);

        bytes memory sig = _claimSig(plm, linkPk, linkSigner, externalRecipient);
        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        plm.claim(linkSigner, externalRecipient, 0, sig);

        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getLiabilities(address(reentrantToken)), 10 ether);
    }

    function test_reentrancy_onClaim_swallowedReentryCannotDoublePay() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(reentrantToken), 10 ether);
        address attacker = makeAddr("attacker");
        bytes memory attackerSig = _claimSig(plm, linkPk, linkSigner, attacker);
        reentrantToken.arm(address(plm), abi.encodeCall(PaymentLinkModule.claim, (linkSigner, attacker, 0, attackerSig)), false);

        _claim(linkSigner, linkPk, externalRecipient);

        assertEq(reentrantToken.reentryAttempts(), 1);
        assertFalse(reentrantToken.lastReentrySucceeded());
        assertEq(bytes4(reentrantToken.lastReentryError()), ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        assertEq(_bal(address(reentrantToken), attacker), 0);
        uint256 fee = uint256(10 ether) * FEE_BPS / 10_000;
        assertEq(_bal(address(reentrantToken), externalRecipient), 10 ether - fee);
        assertEq(_bal(address(reentrantToken), address(plm)), 0);
        assertEq(plm.getLiabilities(address(reentrantToken)), 0);
    }

    function test_reentrancy_onCancel_reverts() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(reentrantToken), 10 ether);
        address attacker = makeAddr("attacker");
        bytes memory attackerSig = _claimSig(plm, linkPk, linkSigner, attacker);
        // The refund to the safe triggers the hook, which tries to claim the same link.
        reentrantToken.arm(address(plm), abi.encodeCall(PaymentLinkModule.claim, (linkSigner, attacker, 0, attackerSig)), true);

        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(linkSigner, 0));
        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        plm.cancel(linkSigner, 0, signers, sigs);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Funded));

        // Swallowed variant: the cancel completes and the attacker gets nothing.
        reentrantToken.arm(address(plm), abi.encodeCall(PaymentLinkModule.claim, (linkSigner, attacker, 0, attackerSig)), false);
        uint256 safeBalBefore = _bal(address(reentrantToken), address(safe));
        plm.cancel(linkSigner, 0, signers, sigs);
        assertFalse(reentrantToken.lastReentrySucceeded());
        assertEq(_bal(address(reentrantToken), attacker), 0);
        assertEq(_bal(address(reentrantToken), address(safe)), safeBalBefore + 10 ether);
    }

    function test_reentrancy_onFund_isBlocked() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(reentrantToken), 10 ether, linkSigner);
        _warpPastDelay();

        // The safe's transfer into the module re-enters fundLink; swallowed so the outer call completes.
        reentrantToken.arm(address(plm), abi.encodeCall(PaymentLinkModule.fundLink, (address(safe))), false);
        plm.fundLink(address(safe));
        assertFalse(reentrantToken.lastReentrySucceeded());
        assertEq(bytes4(reentrantToken.lastReentryError()), ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        assertEq(plm.getLiabilities(address(reentrantToken)), 10 ether);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Funded));
    }

    // ---- shortfall (a loss outside the module) ----

    function test_shortfall_proRataPayoutsAndOtherTokensUnaffected() public {
        (address r1, uint256 r1Pk) = _fundedLink(address(shortfallToken), 100 ether);
        (address r2,) = _fundedLink(address(shortfallToken), 300 ether);
        (address u, uint256 uPk) = _fundedLink(address(usdc), AMOUNT);
        (address p,) = _fundedLink(address(plainToken), 50 ether);

        // -10% for every holder, including the module.
        shortfallToken.shrinkBalances(9, 10);
        assertEq(_bal(address(shortfallToken), address(plm)), 360 ether);
        assertEq(plm.getLiabilities(address(shortfallToken)), 400 ether);

        // r1: 100 * 360 / 400 = 90 gross, fee on the gross.
        uint256 r1Gross = Math.mulDiv(100 ether, 360 ether, 400 ether);
        uint256 r1Fee = r1Gross * FEE_BPS / 10_000;
        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkClaimed(address(safe), r1, externalRecipient, address(shortfallToken), r1Gross - r1Fee, r1Fee);
        _claim(r1, r1Pk, externalRecipient);
        assertEq(r1Gross, 90 ether);

        // r2: 300 * 270 / 300 = 270, refunded to the safe with no fee.
        uint256 safeBefore = _bal(address(shortfallToken), address(safe));
        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.LinkCancelled(address(safe), r2, address(shortfallToken), 270 ether);
        _cancel(r2);
        assertEq(_bal(address(shortfallToken), address(safe)), safeBefore + 270 ether);
        assertEq(plm.getLiabilities(address(shortfallToken)), 0);
        assertEq(_bal(address(shortfallToken), address(plm)), 0);

        // Other tokens pay in full.
        _claim(u, uPk, externalRecipient);
        assertEq(_bal(address(usdc), externalRecipient), AMOUNT - AMOUNT * FEE_BPS / 10_000);
        uint256 safePlainBefore = _bal(address(plainToken), address(safe));
        _cancel(p);
        assertEq(_bal(address(plainToken), address(safe)), safePlainBefore + 50 ether);
    }

    function test_shortfall_claimBelowMinimumWaitsForBacking() public {
        (address linkSigner, uint256 linkPk) = _fundedLink(address(shortfallToken), 100 ether);
        address recipientSafe = _deploySecondSafe(); // fee-free
        bytes memory sig = _claimSig(plm, linkPk, linkSigner, recipientSafe, 100 ether);

        shortfallToken.shrinkBalances(9, 10); // 90 held against 100 owed
        vm.expectRevert(IPaymentLinkModule.PayoutBelowMinimum.selector);
        plm.claim(linkSigner, recipientSafe, 100 ether, sig);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getLiabilities(address(shortfallToken)), 100 ether);

        // Restoring the backing lets the same signature claim in full.
        shortfallToken.mint(address(plm), 10 ether);
        vm.prank(relayer);
        plm.claim(linkSigner, recipientSafe, 100 ether, sig);
        assertEq(_bal(address(shortfallToken), recipientSafe), 100 ether);
        assertEq(_bal(address(shortfallToken), address(plm)), 0);
        assertEq(plm.getLiabilities(address(shortfallToken)), 0);
    }

    function test_shortfall_positiveMinimumRejectsZeroPayout() public {
        (address claimLink, uint256 claimPk) = _fundedLink(address(shortfallToken), 100 ether);
        (address cancelLink,) = _fundedLink(address(shortfallToken), 100 ether);
        shortfallToken.shrinkBalances(0, 1); // nothing held against 200 owed

        bytes memory minOne = _claimSig(plm, claimPk, claimLink, externalRecipient, 1);
        vm.expectRevert(IPaymentLinkModule.PayoutBelowMinimum.selector);
        plm.claim(claimLink, externalRecipient, 1, minOne);

        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(cancelLink, 1));
        vm.expectRevert(IPaymentLinkModule.PayoutBelowMinimum.selector);
        plm.cancel(cancelLink, 1, signers, sigs);

        // A zero minimum still lets the signer close the link with nothing paid.
        _claim(claimLink, claimPk, externalRecipient);
        assertEq(uint8(_status(claimLink)), uint8(IPaymentLinkModule.LinkStatus.Claimed));
        assertEq(_bal(address(shortfallToken), externalRecipient), 0);
        assertEq(plm.getLiabilities(address(shortfallToken)), 100 ether);
    }

    function test_shortfall_fundedCancelBelowMinRefundReverts() public {
        (address linkSigner,) = _fundedLink(address(shortfallToken), 100 ether);
        shortfallToken.shrinkBalances(9, 10); // 90 held against 100 owed

        uint256 nonceBefore = plm.getNonce(address(safe));
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(linkSigner, 100 ether));
        vm.expectRevert(IPaymentLinkModule.PayoutBelowMinimum.selector);
        plm.cancel(linkSigner, 100 ether, signers, sigs);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getNonce(address(safe)), nonceBefore, "a refused cancel uses no nonce");

        // Owners who accept the pro-rata refund sign that as the minimum.
        (signers, sigs) = _ownerSigs(plm.cancelLinkDigest(linkSigner, 90 ether));
        uint256 safeBefore = _bal(address(shortfallToken), address(safe));
        vm.prank(relayer);
        plm.cancel(linkSigner, 90 ether, signers, sigs);
        assertEq(_bal(address(shortfallToken), address(safe)) - safeBefore, 90 ether);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
    }

    function test_cancel_requestedCountsFullAmount_minRefundBoundIntoSignature() public {
        (address linkSigner,) = _newLinkKey();
        _request(address(usdc), AMOUNT, linkSigner);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Requested));

        // The tokens never left the safe, so the refund is the full amount and nothing above it.
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(linkSigner, AMOUNT + 1));
        vm.expectRevert(IPaymentLinkModule.PayoutBelowMinimum.selector);
        plm.cancel(linkSigner, AMOUNT + 1, signers, sigs);

        // A submitter cannot change the signed minimum.
        (signers, sigs) = _ownerSigs(plm.cancelLinkDigest(linkSigner, AMOUNT));
        vm.expectRevert(IPaymentLinkModule.InvalidSignatures.selector);
        plm.cancel(linkSigner, 0, signers, sigs);

        vm.prank(relayer);
        plm.cancel(linkSigner, AMOUNT, signers, sigs);
        assertEq(uint8(_status(linkSigner)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(_pendingTokensLength(), 0);
    }

    function test_escrowShortfall_blocksNewRequestsAndFunding_cancelStillWorks() public {
        _fundedLink(address(shortfallToken), 100 ether);
        (address requested,) = _newLinkKey();
        _request(address(shortfallToken), 10 ether, requested);

        shortfallToken.shrinkBalances(1, 2);

        _warpPastDelay();
        vm.expectRevert(IPaymentLinkModule.EscrowShortfall.selector);
        plm.fundLink(address(safe));

        _cancel(requested);
        assertEq(uint8(_status(requested)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));

        (address next,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(shortfallToken), 1 ether, next, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.EscrowShortfall.selector);
        plm.requestLink(address(safe), address(shortfallToken), 1 ether, next, FEE_BPS, _linkSig(address(shortfallToken), 1 ether, next), signers, sigs);

        // Other tokens are unaffected.
        _request(address(usdc), AMOUNT, next);
        assertEq(plm.getPendingLink(address(safe)), next);
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_shortfall_proRataNeverOverpays(uint96 a1, uint96 a2, uint96 a3, uint16 keepBps, bool firstClaims) public {
        uint256[3] memory amounts = [bound(a1, 1, 100_000 ether), bound(a2, 1, 100_000 ether), bound(a3, 1, 100_000 ether)];
        keepBps = uint16(bound(keepBps, 0, 10_000));

        address[3] memory signers_;
        uint256[3] memory pks;
        uint256 total;
        for (uint256 i = 0; i < 3; i++) {
            (signers_[i], pks[i]) = _fundedLink(address(shortfallToken), amounts[i]);
            total += amounts[i];
        }
        shortfallToken.shrinkBalances(keepBps, 10_000);
        uint256 escrowAfterLoss = _bal(address(shortfallToken), address(plm));

        uint256 paidOut;
        for (uint256 i = 0; i < 3; i++) {
            uint256 balance = _bal(address(shortfallToken), address(plm));
            uint256 liabilities = plm.getLiabilities(address(shortfallToken));
            uint256 expected = balance >= liabilities ? amounts[i] : Math.mulDiv(amounts[i], balance, liabilities);
            uint256 recipientBefore = _bal(address(shortfallToken), address(safe));
            if (i == 0 && firstClaims) {
                address recipient = _deploySecondSafe();
                _claim(signers_[i], pks[i], recipient);
                assertEq(_bal(address(shortfallToken), recipient), expected, "claim to safe pays the pro-rata gross, no fee");
            } else {
                _cancel(signers_[i]);
                assertEq(_bal(address(shortfallToken), address(safe)) - recipientBefore, expected, "cancel refunds the pro-rata gross");
            }
            assertLe(expected, amounts[i]);
            paidOut += expected;
        }
        assertEq(plm.getLiabilities(address(shortfallToken)), 0);
        assertLe(paidOut, escrowAfterLoss, "never pays out more than the escrow holds");
        assertLe(escrowAfterLoss, total);
    }

    // ---- sender-taxed tokens (exits must not skim other links) ----

    /// @dev A token that charges the SENDER funds normally (the safe pays the tax), but any exit
    ///      would cost the module more than it pays out, taken from the other links' escrow.
    ///      Every such exit reverts, so the pooled escrow stays whole; the links are stuck.
    function test_senderTaxedToken_exitsRevert_otherLinksStayWhole() public {
        (address a, uint256 aPk) = _fundedLink(address(taxedToken), 100 ether);
        (address b, uint256 bPk) = _fundedLink(address(taxedToken), 100 ether);
        (address u, uint256 uPk) = _fundedLink(address(usdc), AMOUNT);
        assertEq(_bal(address(taxedToken), address(plm)), 200 ether, "funding delivered exact amounts");
        assertEq(plm.getLiabilities(address(taxedToken)), 200 ether);

        address recipientSafe = _deploySecondSafe();
        address[2] memory links = [a, b];
        uint256[2] memory pks = [aPk, bPk];
        for (uint256 i = 0; i < 2; i++) {
            // External recipient (fee + payout), ether.fi safe (payout only) and cancel all revert.
            bytes memory sig = _claimSig(plm, pks[i], links[i], externalRecipient);
            vm.expectRevert(IPaymentLinkModule.BalanceDeltaMismatch.selector);
            plm.claim(links[i], externalRecipient, 0, sig);

            sig = _claimSig(plm, pks[i], links[i], recipientSafe);
            vm.expectRevert(IPaymentLinkModule.BalanceDeltaMismatch.selector);
            plm.claim(links[i], recipientSafe, 0, sig);

            (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.cancelLinkDigest(links[i], 0));
            vm.expectRevert(IPaymentLinkModule.BalanceDeltaMismatch.selector);
            plm.cancel(links[i], 0, signers, sigs);

            assertEq(uint8(_status(links[i])), uint8(IPaymentLinkModule.LinkStatus.Funded));
        }
        assertEq(_bal(address(taxedToken), address(plm)), 200 ether, "no escrow skimmed");
        assertEq(plm.getLiabilities(address(taxedToken)), 200 ether);

        // Other tokens are unaffected.
        _claim(u, uPk, externalRecipient);
        assertEq(_bal(address(usdc), externalRecipient) + _bal(address(usdc), plFeeReceiver), AMOUNT);
    }

    /// @dev The fee transfer (30 units, untaxed after rounding) succeeds and the payout
    ///      (9,970 units, taxed 99) fails. The whole claim reverts, including the fee transfer.
    function test_senderTaxedToken_feeSucceedsThenPayoutFails_claimFullyReverts() public {
        (address link, uint256 linkPk) = _fundedLink(address(taxedToken), 10_000);
        _fundedLink(address(taxedToken), 100 ether); // backing the payout could have skimmed
        uint256 moduleBefore = _bal(address(taxedToken), address(plm));

        bytes memory sig = _claimSig(plm, linkPk, link, externalRecipient);
        vm.expectRevert(IPaymentLinkModule.BalanceDeltaMismatch.selector);
        plm.claim(link, externalRecipient, 0, sig);

        assertEq(_bal(address(taxedToken), plFeeReceiver), 0, "fee transfer rolled back");
        assertEq(_bal(address(taxedToken), externalRecipient), 0);
        assertEq(_bal(address(taxedToken), address(plm)), moduleBefore);
        assertEq(plm.getLiabilities(address(taxedToken)), 100 ether + 10_000);
        assertEq(uint8(_status(link)), uint8(IPaymentLinkModule.LinkStatus.Funded));
    }

    /// @dev The check is exact, not blanket: a transfer the token does not tax goes through, and a
    ///      requested (unfunded) link in the same token can still be cancelled.
    function test_senderTaxedToken_untaxedExitAndRequestedCancelStillWork() public {
        _fundedLink(address(taxedToken), 100 ether);
        (address small, uint256 smallPk) = _fundedLink(address(taxedToken), 99); // 1% of 99 wei rounds to 0

        address recipientSafe = _deploySecondSafe();
        _claim(small, smallPk, recipientSafe);
        assertEq(_bal(address(taxedToken), recipientSafe), 99);
        assertEq(_bal(address(taxedToken), address(plm)), 100 ether);
        assertEq(plm.getLiabilities(address(taxedToken)), 100 ether);

        (address requested,) = _newLinkKey();
        _request(address(taxedToken), 5 ether, requested);
        _cancel(requested);
        assertEq(uint8(_status(requested)), uint8(IPaymentLinkModule.LinkStatus.Cancelled));
        assertEq(_pendingTokensLength(), 0);
    }

    // ---- fees ----

    function test_setFee_onlyAdminTimelock() public {
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        plm.setFee(10, plFeeReceiver);

        // ADMIN_ROLE alone is not enough.
        address admin = makeAddr("adminOnly");
        vm.prank(owner);
        roleRegistry.grantRole(keccak256("ADMIN_ROLE"), admin);
        vm.prank(admin);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        plm.setFee(10, plFeeReceiver);
    }

    function test_setFee_validatesAndEmits() public {
        vm.startPrank(owner);
        vm.expectRevert(IPaymentLinkModule.FeeTooHigh.selector);
        plm.setFee(101, plFeeReceiver);

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.setFee(1, address(0));

        // The module can never be its own fee receiver (its fee transfer would fail the exact-delta check).
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.setFee(1, address(plm));
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        plm.setFee(0, address(plm));

        address newReceiver = makeAddr("newReceiver");
        vm.expectEmit(true, true, true, true, address(plm));
        emit IPaymentLinkModule.FeeSet(FEE_BPS, 100, plFeeReceiver, newReceiver);
        plm.setFee(100, newReceiver);
        (uint16 feeBps, address receiver) = plm.getFee();
        assertEq(feeBps, 100);
        assertEq(receiver, newReceiver);

        plm.setFee(0, address(0));
        (feeBps, receiver) = plm.getFee();
        assertEq(feeBps, 0);
        assertEq(receiver, address(0));
        vm.stopPrank();
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_claimFee_roundsDownAndConserves(uint96 rawAmount, uint16 rawFee, bool toSafe) public {
        uint16 feeBps = uint16(bound(rawFee, 0, 100));
        uint256 amount = bound(rawAmount, 1, 500_000e6);
        vm.prank(owner);
        plm.setFee(feeBps, plFeeReceiver);

        (address linkSigner, uint256 linkPk) = _newLinkKey();
        _request(address(usdc), amount, linkSigner, feeBps);
        _fund();

        address recipient = toSafe ? _deploySecondSafe() : externalRecipient;
        _claim(linkSigner, linkPk, recipient);

        uint256 expectedFee = toSafe ? 0 : amount * feeBps / 10_000;
        assertEq(_bal(address(usdc), plFeeReceiver), expectedFee);
        assertEq(_bal(address(usdc), recipient), amount - expectedFee);
        assertEq(_bal(address(usdc), address(plm)), 0);
    }

    // ---- upgrade ----

    function test_upgrade_onlyRoleRegistryOwner_preservesState() public {
        (address funded,) = _fundedLink(address(usdc), AMOUNT);
        (address requested,) = _newLinkKey();
        _request(address(usdc), AMOUNT, requested);

        address newImpl = address(new PaymentLinkModule(address(dataProvider), address(cashModule)));
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        UUPSUpgradeable(address(plm)).upgradeToAndCall(newImpl, "");

        vm.prank(owner);
        UUPSUpgradeable(address(plm)).upgradeToAndCall(newImpl, "");
        assertEq(address(uint160(uint256(vm.load(address(plm), 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)))), newImpl);

        assertEq(uint8(_status(funded)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        assertEq(plm.getPendingLink(address(safe)), requested);
        assertEq(plm.getLiabilities(address(usdc)), AMOUNT);
        assertEq(plm.getNonce(address(safe)), 2);
        (uint16 feeBps, address receiver) = plm.getFee();
        assertEq(feeBps, FEE_BPS);
        assertEq(receiver, plFeeReceiver);
    }

    /// @dev Upgrading from storage written before the allowlist existed. A pre-allowlist
    ///      impl never wrote `allowedTokens` (namespace slot + 4), so that state is emulated by
    ///      clearing the entry this fixture set; everything else was written by real lifecycle calls.
    function test_upgrade_fromPreAllowlistState_keepsLinksAndDeniesNewRequests() public {
        (address toClaim, uint256 toClaimPk) = _fundedLink(address(usdc), AMOUNT);
        (address toCancel,) = _fundedLink(address(usdc), AMOUNT);
        (address requested,) = _newLinkKey();
        _request(address(usdc), AMOUNT, requested);

        uint256 allowlistSlot = uint256(0x72f6ddc7d992479425dc8c9c22860bd7f83946c3315c4ff3de0873cbf7571b00) + 4;
        vm.store(address(plm), keccak256(abi.encode(address(usdc), allowlistSlot)), bytes32(0));
        assertFalse(plm.isTokenAllowed(address(usdc)));

        address newImpl = address(new PaymentLinkModule(address(dataProvider), address(cashModule)));
        vm.prank(owner);
        UUPSUpgradeable(address(plm)).upgradeToAndCall(newImpl, "");

        // Existing state survives and every token starts disallowed.
        assertEq(plm.getNonce(address(safe)), 3);
        assertEq(plm.getLiabilities(address(usdc)), 2 * AMOUNT);
        assertEq(plm.getPendingLink(address(safe)), requested);
        (uint16 feeBps, address receiver) = plm.getFee();
        assertEq(feeBps, FEE_BPS);
        assertEq(receiver, plFeeReceiver);
        assertFalse(plm.isTokenAllowed(address(usdc)));

        // New requests wait for governance; existing links fund, claim and cancel.
        _fund();
        assertEq(uint8(_status(requested)), uint8(IPaymentLinkModule.LinkStatus.Funded));
        (address next,) = _newLinkKey();
        (address[] memory signers, bytes[] memory sigs) = _ownerSigs(plm.requestLinkDigest(address(safe), address(usdc), AMOUNT, next, FEE_BPS));
        vm.expectRevert(IPaymentLinkModule.TokenNotAllowed.selector);
        plm.requestLink(address(safe), address(usdc), AMOUNT, next, FEE_BPS, _linkSig(address(usdc), AMOUNT, next), signers, sigs);
        _claim(toClaim, toClaimPk, externalRecipient);
        _cancel(toCancel);
        _cancel(requested);
        assertEq(plm.getLiabilities(address(usdc)), 0);
    }

    // ---- helpers ----

    function _setCanRequestWithdraw(bool allowed) internal {
        address[] memory mods = new address[](1);
        mods[0] = address(plm);
        bool[] memory flags = new bool[](1);
        flags[0] = allowed;
        vm.prank(owner);
        cashModule.configureModulesCanRequestWithdraw(mods, flags);
    }

    function _spendUsdc(uint256 amountUsd) internal {
        address[] memory spendTokens = new address[](1);
        spendTokens[0] = address(usdc);
        uint256[] memory spendAmounts = new uint256[](1);
        spendAmounts[0] = amountUsd;
        Cashback[] memory cashbacks;
        vm.prank(etherFiWallet);
        cashModule.spend(address(safe), keccak256(abi.encode("spend", block.timestamp, amountUsd)), BinSponsor.Reap, spendTokens, spendAmounts, cashbacks);
    }

    uint256 internal safeSaltCounter;

    function _deploySecondSafe() internal returns (address) {
        safeSaltCounter++;
        bytes32 salt = keccak256(abi.encode("payment-link-recipient-safe", safeSaltCounter));
        address[] memory owners = new address[](1);
        owners[0] = makeAddr(string.concat("recipientSafeOwner", vm.toString(safeSaltCounter)));
        vm.prank(owner);
        safeFactory.deployEtherFiSafe(salt, owners, new address[](0), new bytes[](0), 1);
        address deployed = safeFactory.getDeterministicAddress(salt);
        assertTrue(dataProvider.isEtherFiSafe(deployed));
        return deployed;
    }
}

/// @dev A token that is NOT on CashModule's withdraw-asset list.
contract PaymentLinkModuleTestSetupToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }
}
