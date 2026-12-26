// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Rent} from "../src/rent/Rent.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Token} from "./MockRewardToken.sol";

/// v17: 推价钱包可配置 + 偏离熔断。旧写死钱包 0xf050e9C7 私钥已泄露(2026-12-19)。
contract RentV17PriceSetterTest is Test {
    Rent rent;
    address owner = address(0x01);
    address leaked = 0xf050e9C7425A9f6F7496F5dd287F9A3575751Fc6;
    address setter = address(0xBEEF);
    address stranger = address(0x99);

    function setUp() public {
        vm.startPrank(owner);
        Token t = new Token();
        rent = Rent(address(new ERC1967Proxy(address(new Rent()), "")));
        rent.initialize(owner, address(0x11), address(0x22), address(0x33), address(t));
        vm.stopPrank();
    }

    function testVersion18() public view {
        assertEq(rent.version(), 18);
    }

    function testLeakedKeyCannotPush() public {
        vm.prank(leaked);
        vm.expectRevert("has no permission");
        rent.setTokenPriceInUSD(20);
    }

    function testNobodyCanPushWhenSetterUnset() public {
        assertEq(rent.priceSetter(), address(0));
        vm.prank(address(0));
        vm.expectRevert("has no permission");
        rent.setTokenPriceInUSD(20);
    }

    function testOnlyOwnerSetsSetter() public {
        vm.prank(stranger);
        vm.expectRevert();
        rent.setPriceSetter(setter);
        vm.prank(leaked);
        vm.expectRevert();
        rent.setPriceSetter(leaked);
    }

    function testSetterCanPushAndRotate() public {
        vm.prank(owner);
        rent.setPriceSetter(setter);
        vm.prank(setter);
        rent.setTokenPriceInUSD(20);
        (uint256 p, uint256 ts) = rent.tokenPriceInfo();
        assertEq(p, 20);
        assertEq(ts, block.timestamp);

        vm.prank(stranger);
        vm.expectRevert("has no permission");
        rent.setTokenPriceInUSD(21);

        vm.prank(owner);
        rent.setPriceSetter(stranger);
        vm.prank(setter);
        vm.expectRevert("has no permission");
        rent.setTokenPriceInUSD(21);
        vm.prank(stranger);
        rent.setTokenPriceInUSD(21);
        (p, ) = rent.tokenPriceInfo();
        assertEq(p, 21);
    }

    function testDeviationBreaker() public {
        vm.startPrank(owner);
        rent.setPriceSetter(setter);
        rent.setPriceMaxDeviationX(10);
        vm.stopPrank();

        vm.startPrank(setter);
        rent.setTokenPriceInUSD(20);           // no old price -> allowed
        rent.setTokenPriceInUSD(200);          // exactly 10x up -> allowed
        rent.setTokenPriceInUSD(20);           // exactly 10x down -> allowed
        vm.expectRevert("price deviation too large");
        rent.setTokenPriceInUSD(201);          // just over 10x up
        vm.expectRevert("price deviation too large");
        rent.setTokenPriceInUSD(1);            // 20x down
        vm.stopPrank();
        (uint256 p, ) = rent.tokenPriceInfo();
        assertEq(p, 20);
    }

    function testDeviationOffByDefault() public {
        vm.prank(owner);
        rent.setPriceSetter(setter);
        vm.startPrank(setter);
        rent.setTokenPriceInUSD(20);
        rent.setTokenPriceInUSD(1);
        vm.stopPrank();
        (uint256 p, ) = rent.tokenPriceInfo();
        assertEq(p, 1);
    }

    function testOnlyOwnerSetsDeviation() public {
        vm.prank(stranger);
        vm.expectRevert();
        rent.setPriceMaxDeviationX(10);
    }

    // ---- minTokenPrice floor ----
    string constant MID = "m1";

    function _mockFee() internal {
        vm.mockCall(address(0x22), abi.encodeWithSignature("getMachineExtraRentFee(string)", MID), abi.encode(uint256(1e6)));
    }

    function testFloorCapsDlcOnLowPush() public {
        _mockFee();
        vm.prank(owner);
        rent.setPriceSetter(setter);
        vm.prank(setter);
        rent.setTokenPriceInUSD(20);
        uint256 atFloor = rent.getExtraRentFee(MID, 3600);
        assertGt(atFloor, 0);

        vm.prank(setter);
        rent.setTokenPriceInUSD(2);                       // 10x lower price, no floor yet
        assertEq(rent.getExtraRentFee(MID, 3600), atFloor * 10);

        vm.prank(owner);
        rent.setMinTokenPrice(20);
        assertEq(rent.getExtraRentFee(MID, 3600), atFloor); // floor restores

        vm.prank(setter);
        rent.setTokenPriceInUSD(40);                      // above floor -> real price used
        assertEq(rent.getExtraRentFee(MID, 3600), atFloor / 2);
    }

    function testFloorCapsDlcOnOracleFallback() public {
        _mockFee();
        address oracle = address(0x77);
        vm.mockCall(oracle, abi.encodeWithSignature("getTokenPriceInUSD(uint32,address)"), abi.encode(uint256(1)));
        vm.startPrank(owner);
        rent.setOracle(oracle);
        rent.setPriceSetter(setter);
        rent.setMaxPriceAge(1800);
        vm.stopPrank();
        vm.prank(setter);
        rent.setTokenPriceInUSD(20);
        uint256 fresh = rent.getExtraRentFee(MID, 3600);

        vm.warp(block.timestamp + 1801);                   // stale -> oracle price 1 (20x lower)
        assertEq(rent.getExtraRentFee(MID, 3600), fresh * 20);

        vm.prank(owner);
        rent.setMinTokenPrice(20);
        assertEq(rent.getExtraRentFee(MID, 3600), fresh);
    }

    function testFloorCapsBaseMachinePrice() public {
        vm.mockCall(address(0x33), abi.encodeWithSignature("getMachineInfo(string,bool)", MID, true),
            abi.encode(address(0x1234), uint256(500), uint256(0), "g", uint256(0), "c", uint256(1), MID, uint256(0)));
        vm.prank(owner);
        rent.setPriceSetter(setter);
        vm.prank(setter);
        rent.setTokenPriceInUSD(20);
        uint256 atFloor = rent.getBaseMachinePrice(MID, 3600);
        assertGt(atFloor, 0);

        vm.prank(setter);
        rent.setTokenPriceInUSD(2);
        assertEq(rent.getBaseMachinePrice(MID, 3600), atFloor * 10);

        vm.prank(owner);
        rent.setMinTokenPrice(20);
        assertEq(rent.getBaseMachinePrice(MID, 3600), atFloor);
    }

    function testOnlyOwnerSetsFloor() public {
        vm.prank(stranger);
        vm.expectRevert();
        rent.setMinTokenPrice(20);
        vm.prank(leaked);
        vm.expectRevert();
        rent.setMinTokenPrice(1);
    }

    function testZeroPriceRejected() public {
        vm.prank(owner);
        rent.setPriceSetter(setter);
        vm.prank(setter);
        vm.expectRevert("invalid price");
        rent.setTokenPriceInUSD(0);
    }
}
