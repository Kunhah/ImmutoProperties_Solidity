// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { AccessControl } from "@openzeppelin/contracts/access/AccessControl.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";

contract IdentityRegistry is AccessControl, Ownable {
    bytes32 public constant KYC_ADMIN = keccak256("KYC_ADMIN");

    mapping(address => bool) public verified;
    mapping(address => bool) public accredited;

    event VerifiedSet(address indexed who, bool ok);
    event AccreditedSet(address indexed who, bool ok);

    constructor(address admin) Ownable(admin) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(KYC_ADMIN, admin);
    }

    modifier onlyKycAdmin() {
        require(hasRole(KYC_ADMIN, msg.sender) || owner() == msg.sender, "Not KYC admin");
        _;
    }

    function setVerified(address who, bool ok) external onlyKycAdmin {
        verified[who] = ok;
        emit VerifiedSet(who, ok);
    }

    function setAccredited(address who, bool ok) external onlyKycAdmin {
        accredited[who] = ok;
        emit AccreditedSet(who, ok);
    }

    function isVerified(address who) external view returns (bool) {
        return verified[who];
    }

    function isAccredited(address who) external view returns (bool) {
        return accredited[who];
    }
}