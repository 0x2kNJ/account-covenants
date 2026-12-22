// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import {Setup} from "./utils/Setup.sol";
import {IPortableAccountCore as Core} from "../src/interfaces/IPortableAccountCore.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";

import {LeanSphincsSigner} from "./utils/LeanSphincsSigner.sol";

abstract contract Origin is Setup {
    function _initialProof(Core.Signer memory initial, bytes32 digest) private view returns (bytes memory) {
        if (address(initial.verifier) == address(leanSphincsVerifier)) {
            return _pack(LeanSphincsSigner.sign(_key("PQ Alice"), digest, 0));
        }
        return _pack(_ecdsa(aliceKey, digest));
    }

    function _boot(Core.Signer memory first) internal returns (address addr) {
        PackedUserOperation memory op = _deployOp(first, 42, "");
        addr = op.sender;
        vm.deal(addr, 1 ether);
        op.signature = _initialProof(first, entryPoint.getUserOpHash(op));
        _handle(op);
        assertEq(addr, factory.getAddress(first, 42));
    }

    function _checkOwner(address addr, Core.Signer memory expected) internal view {
        _assertSigner(Core(addr), expected);
    }
}
