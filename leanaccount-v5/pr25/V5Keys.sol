// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import {LeanAccountBase} from "./LeanAccountBase.sol";
import {SignerValidation} from "./libraries/SignerValidation.sol";

import {FrameClaims} from "./libraries/FrameClaims.sol";

abstract contract V5Keys is LeanAccountBase {
    function _owners() internal view returns (Signer[] memory list) {
        list = new Signer[](1);
        list[0] = _currentSigner();
    }

    function _verify(Signer[] memory list, bytes calldata proof, bytes32 digest) internal view returns (bool) {
        return
            list.length == 1 && proof.length > 1 && proof[0] == 0 && SignerValidation.verify(list[0], digest, proof[1:]);
    }

    function _install(Signer[] memory next) internal {
        require(next.length == 1, NoSigner());
        _replaceSigner(next[0], FrameClaims.resolve(next[0]));
    }
}
