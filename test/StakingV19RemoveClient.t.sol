// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {NFTStaking} from "../src/NFTStaking.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// v19: DLC client wallets 可以删除; 全局手续费 / 额外价格上限 / 改个人版 只有 owner 能做。
contract StakingV19RemoveClientTest is Test {
    NFTStaking st;
    address owner = address(0x1);
    address leaked = 0x0aF6C81bd80dFeDe3BB4482901F38b467D872bAf;
    address inUse = address(0xBEEF);
    string[] ids;

    event DLCClientWalletRemoved(address indexed wallet);

    function setUp() public {
        bytes memory init = abi.encodeWithSelector(NFTStaking.initialize.selector, owner, address(0x10), address(0x11), address(0x12), address(0x13), uint8(1));
        st = NFTStaking(address(new ERC1967Proxy(address(new NFTStaking()), init)));
        address[] memory a = new address[](2);
        a[0] = leaked;
        a[1] = inUse;
        vm.prank(owner);
        st.setDLCClientWallets(a);
        ids.push("m1");
    }

    function one(address x) internal pure returns (address[] memory a) {
        a = new address[](1);
        a[0] = x;
    }

    function config(address to) internal pure returns (NFTStaking.BeneficiaryInfo[] memory b) {
        b = new NFTStaking.BeneficiaryInfo[](1);
        b[0].beneficiary = to;
        b[0].rate = 100;
    }

    function testRemovedWalletLosesTheRight() public {
        vm.prank(owner);
        st.setMaxExtraRentFeeInUSDPerMinutes(1000);
        vm.startPrank(leaked); // before: it can
        st.setExtraRentFeeByAdmin(ids, 1);
        st.setMachineConfig("m1", config(leaked));
        vm.stopPrank();

        vm.expectEmit(true, false, false, false);
        emit DLCClientWalletRemoved(leaked);
        vm.prank(owner);
        st.removeDLCClientWallets(one(leaked));
        assertFalse(st.dlcClientWalletAddress(leaked));

        vm.startPrank(leaked);
        vm.expectRevert(NFTStaking.NotAdmin.selector);
        st.validateMachineIds(ids, true);
        vm.expectRevert(NFTStaking.NotAdmin.selector);
        st.setExtraRentFeeByAdmin(ids, 1);
        vm.expectRevert(NFTStaking.NotAdmin.selector);
        st.setMachineConfig("m1", config(leaked));
        vm.stopPrank();

        assertTrue(st.dlcClientWalletAddress(inUse));
        vm.startPrank(inUse); // the wallets in use work as before
        st.setExtraRentFeeByAdmin(ids, 7);
        assertEq(st.getMachineExtraRentFee("m1"), 7);
        st.setMachineConfig("m1", config(address(0x55)));
        vm.stopPrank();
    }

    function testPlatformWideSettingsAreOwnerOnly() public {
        vm.startPrank(inUse);
        vm.expectRevert();
        st.setGlobalConfig(99, config(inUse));
        vm.expectRevert();
        st.setMaxExtraRentFeeInUSDPerMinutes(1e18);
        vm.expectRevert();
        st.setMachineToPersonal(ids);
        vm.stopPrank();

        vm.startPrank(owner);
        st.setGlobalConfig(20, config(address(0x55)));
        assertEq(st.platformFeeRate(), 20);
        st.setMaxExtraRentFeeInUSDPerMinutes(450000);
        st.setMachineToPersonal(ids);
        assertTrue(st.isPersonalMachine("m1"));
        vm.stopPrank();
    }

    function testOnlyOwnerRemovesAndAddAgainWorks() public {
        vm.prank(leaked);
        vm.expectRevert();
        st.removeDLCClientWallets(one(inUse));
        vm.startPrank(owner);
        st.removeDLCClientWallets(one(leaked));
        st.setDLCClientWallets(one(leaked)); // must not say AddressExists
        vm.stopPrank();
        assertTrue(st.dlcClientWalletAddress(leaked) && st.dlcClientWalletAddress(inUse));
    }
}
