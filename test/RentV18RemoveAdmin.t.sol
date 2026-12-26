// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Rent} from "../src/rent/Rent.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Token} from "./MockRewardToken.sol";

/// v18: 白名单管理员可以删除。换下来的旧钱包(含泄露的 0x36Ede4Fe)不再能下架机器或 0 积分包月。
contract RentV18RemoveAdminTest is Test {
    Rent rent;
    address owner = address(0x01);
    address leaked = 0x36Ede4Fe3CD9F270747f07c15D8098F10dF6D8e8;
    address inUse = address(0xBEEF);
    string[] ids;

    event RentWhiteListAdminRemoved(address indexed admin);

    function setUp() public {
        vm.startPrank(owner);
        rent = Rent(address(new ERC1967Proxy(address(new Rent()), "")));
        rent.initialize(owner, address(0x11), address(0x22), address(0x33), address(new Token()));
        address[] memory a = new address[](2);
        a[0] = leaked;
        a[1] = inUse;
        rent.setAdminsToAddRentWhiteList(a);
        vm.stopPrank();
        ids.push("m1");
    }

    function one(address x) internal pure returns (address[] memory a) {
        a = new address[](1);
        a[0] = x;
    }

    function testRemovedAdminLosesBothRights() public {
        vm.prank(leaked);
        rent.setRentingWhitelist(ids, true);
        assertTrue(rent.rentWhitelist("m1"));

        vm.expectEmit(true, false, false, false);
        emit RentWhiteListAdminRemoved(leaked);
        vm.prank(owner);
        rent.removeAdminsFromRentWhiteList(one(leaked));
        assertFalse(rent.adminsToSetRentWhiteList(leaked));

        vm.prank(leaked);
        vm.expectRevert("has no permission to set renting whitelist");
        rent.setRentingWhitelist(ids, false);
        vm.prank(leaked);
        vm.expectRevert("not monthly rent admin");
        rent.rentProxyMachineMonthly(address(0x77), "m1", 0);

        // the others and the machines stay as they were
        assertTrue(rent.adminsToSetRentWhiteList(inUse));
        assertTrue(rent.rentWhitelist("m1"));
        vm.prank(inUse);
        rent.setRentingWhitelist(ids, false);
        assertFalse(rent.rentWhitelist("m1"));
    }

    function testOnlyOwnerRemoves() public {
        vm.prank(leaked);
        vm.expectRevert();
        rent.removeAdminsFromRentWhiteList(one(inUse));
        vm.prank(inUse);
        vm.expectRevert();
        rent.removeAdminsFromRentWhiteList(one(leaked));
        assertTrue(rent.adminsToSetRentWhiteList(leaked) && rent.adminsToSetRentWhiteList(inUse));
    }

    function testUnknownAddressAndAddAgain() public {
        vm.startPrank(owner);
        rent.removeAdminsFromRentWhiteList(one(address(0x5))); // no revert
        rent.removeAdminsFromRentWhiteList(one(leaked));
        rent.setAdminsToAddRentWhiteList(one(leaked));
        vm.stopPrank();
        assertTrue(rent.adminsToSetRentWhiteList(leaked));
    }
}
