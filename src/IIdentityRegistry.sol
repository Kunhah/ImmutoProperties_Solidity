// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

interface IIdentityRegistry {
    function isVerified(address who) external view returns (bool);
    function isAccredited(address who) external view returns (bool);
}
