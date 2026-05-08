// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";
import { IdentityRegistry } from "../src/IdentityRegistry.sol";
import { ERC3643CompliantTokenizedMarketplace } from "../src/ERC3643CompliantTokenizedMarketplace.sol";

contract Deploy is Script {
    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address admin = vm.addr(pk);
        string memory tokenUri = vm.envOr("TOKEN_BASE_URI", string("https://immuto.example/api/tokens/{id}.json"));

        vm.startBroadcast(pk);

        IdentityRegistry registry = new IdentityRegistry(admin);
        ERC3643CompliantTokenizedMarketplace market =
            new ERC3643CompliantTokenizedMarketplace(tokenUri, admin, address(registry));

        vm.stopBroadcast();

        console2.log("IdentityRegistry:", address(registry));
        console2.log("ERC3643Market:   ", address(market));
        console2.log("Admin:           ", admin);
    }
}
