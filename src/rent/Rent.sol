// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import "../interface/IStakingContract.sol";
import "../interface/IRewardToken.sol";
import "../interface/IRentContract.sol";
import "../interface/IPrecompileContract.sol";
import "../interface/IDBCAIContract.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../interface/IOracle.sol";

/// @custom:oz-upgrades-from OldRent
contract Rent is Initializable, OwnableUpgradeable, UUPSUpgradeable, ReentrancyGuardUpgradeable {
    uint8 public constant SECONDS_PER_BLOCK = 6;
    uint256 public constant REPORT_RESERVE_AMOUNT = 10_000 ether;
    uint256 public constant SLASH_AMOUNT = 10_000 ether;
    uint256 public constant ONE_CALC_POINT_USD_VALUE_PER_MONTH = 5_080;
    uint256 public constant FACTOR = 10_000;
    uint256 public constant USD_DECIMALS = 1_000_000;

    IRewardToken public feeToken;
    IPrecompileContract public precompileContract;
    IStakingContract public stakingContract;
    IDBCAIContract public dbcAIContract;

    address public canUpgradeAddress;
    uint256 public lastRentId;
    uint256 public totalBurnedAmount;
    uint8 public voteThreshold;
    bool public registered;
    RentGPUInfo public rentGPUInfo;

    enum SlashType {
        Offline,
        RenterReport
    }

    enum NotifyType {
        ContractRegister,
        MachineRegister,
        MachineUnregister,
        MachineOnline,
        MachineOffline
    }

    enum Vote {
        None,
        Yes,
        No,
        Finished
    }

    struct RentInfo {
        address stakeHolder;
        string machineId;
        uint256 rentStatTime;
        uint256 rentEndTime;
        address renter;
    }

    struct BurnedDetail {
        uint256 rentId;
        uint256 burnTime;
        uint256 burnDLCAmount;
        address renter;
    }

    struct BurnedInfo {
        BurnedDetail[] details;
        uint256 totalBurnedAmount;
    }

    struct SlashInfo {
        address stakeHolder;
        string machineId;
        uint256 slashAmount;
        uint256 rentStartAtTimestamp;
        uint256 rentEndAtTimestamp;
        uint256 rentedDurationSeconds;
        address renter;
        SlashType slashType;
        uint256 createdAt;
        bool paid;
    }

    struct RentGPUInfo {
        uint256 rentedGPUCount;
        uint256 rentingGPUCount;
    }

    address[] public adminsToApprove;
    string[] public pendingSlashMachineIds;

    mapping(uint256 => RentInfo) public rentId2RentInfo;
    mapping(string => uint256) public machineId2RentId;
    mapping(address => uint256[]) public renter2RentIds;
    mapping(string => BurnedInfo) public machineId2BurnedInfo;
    mapping(string => SlashInfo) public machineId2SlashInfo;
    mapping(string => mapping(address => Vote)) public pendingSlashMachineId2ApprovedAdmins;
    mapping(string => uint8) public pendingSlashMachineId2ApprovedCount;
    mapping(string => uint8) public pendingSlashMachineId2RefuseCount;
    mapping(address => uint256) public stakeHolder2RentFee;
    mapping(address => RentGPUInfo) public stakeHolder2RentGPUInfo;
    mapping(string => uint256) public machineId2LastRentEndBlock;
    mapping(string => SlashInfo[]) public machineId2SlashInfos;

    struct FeeInfo {
        uint256 baseFee;
        uint256 extraFee;
        uint256 platformFee;
        bool isV1;  // true: extraFee 是 DLC (V1); false: extraFee 是 Point Token (V2，默认值，兼容旧数据)
    }

    IOracle public oracle;
    mapping(uint256 => FeeInfo) public rentId2FeeInfoInDLC;
    mapping(string => bool) public rentWhitelist;
    mapping(address => bool) public adminsToSetRentWhiteList;
    mapping(string => bool) public machine2ProxyRented;
    mapping(string => address) public machine2ProxyRentPayer;
    struct TokenPriceInfo{
        uint256 price;
        uint256 timestamp;
    }
    TokenPriceInfo public tokenPriceInfo;

    // v5: monthly rental flag — skip slash on offline, endRent clears it
    mapping(string => bool) public machineId2IsMonthlyRent;

    // v6: unpaid slash counter — O(1) check instead of O(n) array scan
    mapping(string => uint256) public machineId2UnpaidSlashCount;

    // v7: last slash timestamp — O(1) query for last penalty time
    mapping(string => uint256) public machineId2LastSlashTimestamp;

    // v8: rent whitelist counter — total number of machines in rent whitelist
    uint256 public rentWhitelistCount;

    // v13 [2026-05-31]: DLC 租赁价格加成系数 (basis points, FACTOR=10000 表示 100% 不涨)。
    // 仅作用于 DLC 计价的 getBaseMachinePrice / getExtraRentFee，不影响积分路径 (getBaseMachinePriceInUSD / getExtraRentFeeInPoint / getExtraRentFeeInUSD)。
    // ⚠️ UUPS 升级后默认值为 0；getter 内将 0 视为 FACTOR(不涨) 作为安全 fallback，避免「升级完成、owner 尚未 set」窗口期 DLC 价格归零。
    // owner 调 setDlcPriceMarkupBps(10600) 即 DLC 价 +6%。本合约无 __gap，此变量必须追加在所有 storage 变量末尾。
    uint256 public dlcPriceMarkupBps;

    // v14 [2026-06-12]: per-renewal escrow 台账, 支撑 adminReverseUnpaidRenewal 精确撤销"平台已垫付但用户未付款"的续租。
    // _renewRentV2 每笔续租 push 一条记录(当时的秒数+各 fee), 撤销时按 index 撤回该笔精确金额并标 consumed(防重复撤),
    // 保证撤销秒数与 fee 同步、与续租入账一一对应, 杜绝"秒和钱解耦"导致的超额退款/DoS。⚠️ 必须追加在所有 storage 末尾。
    struct RenewalSegment {
        uint256 rentSeconds;
        uint256 baseFee;     // DLC
        uint256 platformFee; // DLC
        uint256 extraFee;    // Point/DLP
        address payer;       // 该笔续租的实际链上付款方(msg.sender), 撤销退款发回此地址, 杜绝退错向盗款
        bool consumed;
    }
    mapping(uint256 => RenewalSegment[]) public rentId2RenewalSegments;

    // v15 [2026-06-13]: clawback 专用低权限运维钱包。adminReverseUnpaidRenewal 改为 owner||clawbackAdmin 可调,
    //   让自动追回任务用此低权限钱包(KMS 签名)上链, 避免把 owner(冷钱包/可升级合约)私钥放后端。
    //   该角色权限极小: 只能调 adminReverseUnpaidRenewal 撤销"未付款续租", 退款只发回链上记录的 seg.payer(平台垫付方),
    //   改不了收款地址、碰不到其他资金、不能升级 → 即使泄露危害可控。⚠️ 无 __gap, 必须追加在所有 storage 末尾。
    address public clawbackAdmin;

    // v16 [2026-06-13]: 推送价最大有效期(秒)。getTokenPrice 中若推送价超此龄则回退 oracle, 防喂价 cron 死后链上价
    //   永久冻结、DLC 计价租金按陈旧价烧错钱。0=不启用(行为同旧版)。owner 设。⚠️ 无 __gap, 追加在 storage 末尾。
    uint256 public maxPriceAge;

    // v17 [2026-12-19]: 推价钱包改为可配置。原 setTokenPriceInUSD 写死 0xf050e9C7, 该私钥 2026-12-19 确认泄露
    //   (钱包余额被转走), 写死地址无法更换。⚠️ 无 __gap, 追加在 storage 末尾。
    //   priceSetter==0 时任何人都推不了价(升级后到 owner 设新钱包之前的状态)。
    address public priceSetter;
    // v17: 单次推价偏离熔断倍数(同 RentDBC)。0=关; >0 时新价须在 [old/X, old*X] 内, 防推价钥匙被盗推离谱价。
    uint256 public priceMaxDeviationX;
    // v17: DLC 价地板(同 setTokenPriceInUSD 单位, 1e6=1 USD; 20 = $0.00002)。0=关。
    //   getTokenPrice 返回值不低于它 → 不管推价断档回退 oracle 市价、还是推价钥匙被盗推低价,
    //   每笔 DLC 计价租金都不会超过按地板价算出的数(2026-12-19 两次断档多付约 5000 万 DLC)。
    uint256 public minTokenPrice;

    event PriceSetterSet(address indexed oldSetter, address indexed newSetter);
    event PriceMaxDeviationXSet(uint256 x);
    event MinTokenPriceSet(uint256 price);
    event RentWhiteListAdminRemoved(address indexed admin);

    event RentMachine(
        address indexed machineOnwer,
        uint256 rentId,
        string machineId,
        uint256 rentEndTime,
        address renter,
        uint256 rentFee
    );
    event EndRentMachine(
        address machineOnwer, 
        uint256 rentId, 
        string machineId, 
        uint256 rentEndTime, 
        address renter
    );

    event RenewRent(
        address indexed machineOnwer,
        string machineId,
        uint256 rentId,
        uint256 additionalRentSeconds,
        uint256 additionalRentFee,
        address renter
    );
    event ExtraRentFeeTransfer(address indexed machineOnwer, uint256 rentId, uint256 amount);
    event DlcPriceMarkupUpdated(uint256 oldBps, uint256 newBps);
    event ClawbackAdminUpdated(address indexed oldAdmin, address indexed newAdmin);
    // [v15] 每笔续租入账时 emit 真实 renewalIndex(=segment 数组下标), 让链下精确记录该笔在链上的 index,
    //   clawback 时按此 index 精确撤销, 杜绝"按 DB 数组位置推断 index"导致的错位(误撤已付款续租)。
    event RenewalSegmentRecorded(uint256 indexed rentId, uint256 renewalIndex, address payer, uint256 rentSeconds);
    event ReportMachineFault(uint256 rentId, string machineId, address reporter);
    event BurnedFee(
        string machineId, uint256 rentId, uint256 burnTime, uint256 burnDLCAmount, address renter, uint8 rentGpuCount
    );
    event PayBackFee(string machineId, uint256 rentId, address renter, uint256 amount);
    event PayBackExtraFee(string machineId, uint256 rentId, address renter, uint256 amount);
    event PayBackExtraFeeShortfall(string machineId, uint256 rentId, address renter, uint256 owed, uint256 actual);
    event PayBackPointFee(string machineId, uint256 rentId, address renter, uint256 amount);
    event RentTime(uint256 totalRentSenconds, uint256 usedRentSeconds);
    event PayToContractOnRent(uint256 rentId, address renter, uint256 totalRentFee);
    event RentFee(uint256 rentId, address renter, uint256 baseRentFee, uint256 extraRentFee, uint256 platformFee);

    event RenterPayExtraRentFee(uint256 rentId, address renter, uint256 amount);
    event ApprovedReport(string machineId, address admin);
    event RefusedReport(string machineId, address admin);
    event ExecuteReport(string machineId, Vote vote);
    event MachineRegister(string machineId, uint256 calcPoint);
    event MachineUnregister(string machineId, uint256 calcPoint);
    event PaidSlash(string machineId);
    event SlashMachineOnOffline(
        address indexed stakeHolder,
        string machineId,
        address indexed renter,
        uint256 slashAmount,
        uint256 rentStartAt,
        uint256 rentEndAt,
        SlashType slashType
    );
    event RemoveCalcPointOnOffline(string machineId);
    event AddCalcPointOnline(string machineId);

    event AddBackCalcPointOnOnline(string machineId, uint256 calcPoint);
    event PlatformFeeTransfer(address indexed machineOnwer, uint256 rentId, uint256 amount);
    event TokenPriceUpdated(uint256 oldPrice, uint256 newPrice, uint256 timestamp);

    error NotApproveAdmin();
    error ZeroCalcPoint();
    error CallerNotStakingContract();
    error ZeroAddress();
    error CanNotUpgrade(address);
    error CountOfApproveAdminsShouldBeFive();
    error ElementNotFound();
    error uint256Overflow();
    error InvalidRentDuration(uint256 rentDuration);
    error MachineCanNotRent();
    error RentDurationTooLong(uint256 rentDuration, uint256 maxRentDuration);
    error RenTimeCannotOverMachineUnstakeTime();
    error MachineCanNotRentWithin100BlocksAfterLastRent();
    error BalanceNotEnough();
    error PointNotEnough();
    error RentEnd();
    error RentNotEnd();
    error NotRenter();
    error RentingNotExist();
    error MachineNotRented();
    error ReserveAmountForReportShouldBe10000();
    error ReportedMachineNotFound();
    error VoteFinished();
    error NotDBCAIContract();
    error RewardNotStart();
    error NotValidMachineId();
    error RenterAndPayerIsSame();
    error ProxyRentCanNotEndByRenter();
    error NotProxyRentingMachine();
    error NoUnpaidSlash();

    event SlashPaidByStakeHolder(string machineId, address stakeHolder, address renter, uint256 amount);

    // [v12 PayoutWallet] NFTStaking 跨合约查询失败时 emit, 后端可监听降级状态
    event PayoutLookupFailed(address indexed stakeHolder);

    modifier onlyApproveAdmins() {
        bool found = false;
        for (uint8 i = 0; i < adminsToApprove.length; i++) {
            if (msg.sender == adminsToApprove[i]) {
                found = true;
                break;
            }
        }
        require(found, NotApproveAdmin());
        _;
    }

    modifier onlyStakingContract() {
        require(msg.sender == address(stakingContract), CallerNotStakingContract());
        _;
    }

    modifier onlyDBCAIContract() {
        require(msg.sender == address(dbcAIContract), NotDBCAIContract());
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _initialOwner,
        address _precompileContract,
        address _stakingContract,
        address _dbcAIContract,
        address _feeToken
    ) public initializer {
        __Ownable_init(_initialOwner);
        __UUPSUpgradeable_init();
        __ReentrancyGuard_init();
        feeToken = IRewardToken(_feeToken);
        precompileContract = IPrecompileContract(_precompileContract);
        stakingContract = IStakingContract(_stakingContract);
        dbcAIContract = IDBCAIContract(_dbcAIContract);
        voteThreshold = 3;
        canUpgradeAddress = msg.sender;
    }

    /// @notice Reinitialize function for upgrading from previous versions
    /// @dev This function should be called after upgrading to initialize ReentrancyGuard
    function reinitialize() public reinitializer(2) {
        __ReentrancyGuard_init();
    }

    function _authorizeUpgrade(address newImplementation) internal view override {
        require(newImplementation != address(0), ZeroAddress());
        require(msg.sender == canUpgradeAddress, CanNotUpgrade(msg.sender));
    }

    function setCanUpgradeAddress(address addr) external onlyOwner {
        require(addr != address(0), ZeroAddress());
        canUpgradeAddress = addr;
    }

    function setDBCAIContract(address addr) external onlyOwner {
        require(addr != address(0), ZeroAddress());
        dbcAIContract = IDBCAIContract(addr);
    }

    function setOracle(address addr) external onlyOwner {
        require(addr != address(0), ZeroAddress());
        oracle = IOracle(addr);
    }

    function setAdminsToApproveMachineFaultReporting(address[] calldata admins) external onlyOwner {
        require(admins.length == 5, CountOfApproveAdminsShouldBeFive());
        adminsToApprove = admins;
    }

    function setFeeToken(address _feeToken) external onlyOwner {
        require(_feeToken != address(0x0), ZeroAddress());
        feeToken = IRewardToken(_feeToken);
    }

    function setStakingContract(address addr) external onlyOwner {
        require(addr != address(0), ZeroAddress());
        stakingContract = IStakingContract(addr);
    }

    function setPrecompileContract(address _precompileContract) external onlyOwner {
        require(_precompileContract != address(0x0), ZeroAddress());
        precompileContract = IPrecompileContract(_precompileContract);
    }

    function findUintIndex(uint256[] memory arr, uint256 v) internal pure returns (uint256) {
        for (uint256 i = 0; i < arr.length; i++) {
            if (arr[i] == v) {
                return i;
            }
        }
        revert ElementNotFound();
    }

    function removeValueOfUintArray(uint256 v, uint256[] storage arr) internal {
        uint256 index = findUintIndex(arr, v);
        arr[index] = arr[arr.length - 1];
        arr.pop();
    }

    function findStringIndex(string[] memory arr, string memory v) internal pure returns (uint256) {
        for (uint256 i = 0; i < arr.length; i++) {
            if (keccak256(abi.encodePacked(arr[i])) == keccak256(abi.encodePacked(v))) {
                return i;
            }
        }
        revert ElementNotFound();
    }

    function removeValueOfStringArray(string memory addr, string[] storage arr) internal {
        uint256 index = findStringIndex(arr, addr);
        arr[index] = arr[arr.length - 1];
        arr.pop();
    }

    function getNextRentId() internal returns (uint256) {
        require(lastRentId < type(uint256).max, uint256Overflow());
        lastRentId += 1;
        return lastRentId;
    }

    function resonFoCanNotRent(string calldata machineId) public view returns (string memory reson) {
        if (!inRentWhiteList(machineId)) {
            return "not in rent whitelist";
        }
        if (isRented(machineId)) {
            return "is rented";
        }
        if (!stakingContract.isStaking(machineId)) {
            return "not in staking";
        }

        if (stakingContract.machineIsBlocked(machineId)) {
            return "is blocked(in blacklist)";
        }

        if (stakingContract.isStakingButOffline(machineId)) {
            return "is staking but offline";
        }

        (,, uint256 rewardEndAt) = stakingContract.getGlobalState();
        if (rewardEndAt == stakingContract.getRewardDuration() || rewardEndAt < block.timestamp) {
            return "not enough staking duration";
        }

        (, ,, uint256 endAtTimestamp, uint256 nextRenterCanRentAt,, bool isOnline, bool isRegistered) =
            stakingContract.getMachineInfo(machineId);
    
        if (!isOnline){
            return "is offline";
        }
        if (!isRegistered){
            return "not registered";
        }


        if (nextRenterCanRentAt > block.timestamp || nextRenterCanRentAt == 0) {
            // not reach the start rent block number yet
            return "can not rent before next renter can rent time";
        }
        if (endAtTimestamp > 0) {
            if (!(endAtTimestamp > block.timestamp && endAtTimestamp - block.timestamp > 1 hours)){
                return "machine staking time less than 1 hours";
            }
        }

        return "";
    }

    function canRent(string calldata machineId) public view returns (bool) {
        if (!inRentWhiteList(machineId)) {
            return false;
        }
        if (isRented(machineId)) {
            return false;
        }
        if (!stakingContract.isStaking(machineId)) {
            return false;
        }

        if (stakingContract.machineIsBlocked(machineId)) {
            return false;
        }

        if (stakingContract.isStakingButOffline(machineId)) {
            return false;
        }

        (,, uint256 rewardEndAt) = stakingContract.getGlobalState();
        if (rewardEndAt == stakingContract.getRewardDuration()) {
            return false;
        }
        if (rewardEndAt < block.timestamp) {
            return false;
        }

        (,,, uint256 endAtTimestamp, uint256 nextRenterCanRentAt,, bool isOnline, bool isRegistered) =
            stakingContract.getMachineInfo(machineId);
        if (!isOnline || !isRegistered) {
            return false;
        }

        if (nextRenterCanRentAt > block.timestamp || nextRenterCanRentAt == 0) {
            // not reach the start rent block number yet
            return false;
        }
        if (endAtTimestamp > 0) {
            return endAtTimestamp > block.timestamp && endAtTimestamp - block.timestamp > 1 hours;
        }

        return endAtTimestamp == 0;
    }

    function getMachineInfo(string memory machineId)
        public
        view
        returns (uint256 availableRentHours, uint256 reservedAmount, uint256 rentFeePerHour)
    {
        (,,, uint256 endAt,, uint256 _reservedAmount,,) = stakingContract.getMachineInfo(machineId);
        uint256 rentFee = getMachinePrice(machineId, 1 hours / SECONDS_PER_BLOCK);
        if (isRented(machineId)) {
            return (0, _reservedAmount, rentFee);
        }

        return ((endAt - block.timestamp) / 1 hours, _reservedAmount, rentFee);
    }

    function getMachinePrice(string memory machineId, uint256 rentSeconds) public view returns (uint256){
        uint256 baseMachinePrice = getBaseMachinePrice(machineId, rentSeconds);
        uint256 extraRentFee = getExtraRentFee(machineId, rentSeconds);
        (,, uint256 platformFeeRate) = stakingContract.getMachineConfig(machineId);
        uint256 platformFee = (baseMachinePrice + extraRentFee) * platformFeeRate / 100;
        uint256 totalFee = baseMachinePrice + extraRentFee + platformFee;
        return totalFee;
    }

    function getMachinePriceV2(string memory machineId, uint256 rentSeconds) public view returns (uint256){
        uint256 baseMachinePrice = getBaseMachinePrice(machineId, rentSeconds);
        uint256 extraRentFee = getExtraRentFee(machineId, rentSeconds);
        (,, uint256 platformFeeRate) = stakingContract.getMachineConfig(machineId);
        uint256 platformFee = (baseMachinePrice + extraRentFee) * platformFeeRate / 100;
        uint256 totalFee = baseMachinePrice + platformFee;
        return totalFee;
    }

    function getMachinePriceInUSD(string memory machineId, uint256 rentSeconds) public view returns  ( uint256 totalFee, uint256 baseMachinePrice, uint256 extraRentFee, uint256 platformFee) {
        baseMachinePrice = getBaseMachinePriceInUSD(machineId, rentSeconds);
        extraRentFee = getExtraRentFeeInUSD(machineId, rentSeconds);
        (,, uint256 platformFeeRate) = stakingContract.getMachineConfig(machineId);
        platformFee = (baseMachinePrice + extraRentFee) * platformFeeRate / 100;
        totalFee = baseMachinePrice + extraRentFee + platformFee;
        return (totalFee, baseMachinePrice, extraRentFee, platformFee);
    }

    function getBaseMachinePriceInUSD(string memory machineId, uint256 rentSeconds) public view returns (uint256) {
        (, uint256 calcPointInFact,,,,,,,) = dbcAIContract.getMachineInfo(machineId, true);
        require(calcPointInFact > 0, ZeroCalcPoint());

        // calcPont factor : 10000 ; ONE_CALC_POINT_USD_VALUE_PER_MONTH factor: 10000
        uint256 totalFactor = FACTOR * FACTOR;

        uint256 rentFeeUSD = USD_DECIMALS * rentSeconds * calcPointInFact * ONE_CALC_POINT_USD_VALUE_PER_MONTH / 30 / 24
            / 60 / 60 / totalFactor;
        rentFeeUSD = rentFeeUSD * 6 / 10; // 60% of the total rent fee
        return rentFeeUSD;
    }

    function setTokenPriceInUSD(uint256 price) external  {
        require(price > 0, "invalid price");
        require(priceSetter != address(0) && msg.sender == priceSetter, "has no permission");
        uint256 oldPrice = tokenPriceInfo.price;
        if (priceMaxDeviationX > 0 && oldPrice > 0) {
            require(
                price <= oldPrice * priceMaxDeviationX && price * priceMaxDeviationX >= oldPrice,
                "price deviation too large"
            );
        }
        tokenPriceInfo.price = price;
        tokenPriceInfo.timestamp = block.timestamp;
        emit TokenPriceUpdated(oldPrice, price, block.timestamp);
    }

    function _rawTokenPrice() internal view returns (uint256) {
        if (tokenPriceInfo.timestamp > 0 && tokenPriceInfo.price > 0) {
            // [SECURITY-fix M-5 v16] 配置了 maxPriceAge 且推送价超龄 → 回退 oracle。原代码只要有推送价就一直用,
            //   喂价 cron 死掉后链上价永久冻结, DLC 计价租金按陈旧价烧错钱(市场跌时少收)。移植自 RentDBC.sol。
            if (maxPriceAge != 0 && block.timestamp - tokenPriceInfo.timestamp > maxPriceAge
                && address(oracle) != address(0)) {
                return oracle.getTokenPriceInUSD(10, address(feeToken));
            }
            return tokenPriceInfo.price;
        }
        return oracle.getTokenPriceInUSD(10, address(feeToken));
    }

    function getTokenPrice() internal view returns (uint256) {
        uint256 p = _rawTokenPrice();
        // v17: 地板价。只会让 DLC 价更高 → 收的 DLC 更少, 不会多收。
        if (minTokenPrice > 0 && p < minTokenPrice) {
            return minTokenPrice;
        }
        return p;
    }

    function getBaseMachinePrice(string memory machineId, uint256 rentSeconds) public view returns (uint256) {

        uint256 rentFeeUSD = getBaseMachinePriceInUSD(machineId,rentSeconds);
        uint256 dlcUSDPrice = getTokenPrice();

        uint256 baseRentFeeUSD = 1e18 * rentFeeUSD / dlcUSDPrice;
        // v13: 应用 DLC 价格加成 (dlcPriceMarkupBps==0 视为 FACTOR 不涨, 避免升级窗口期归零)
        uint256 markup = dlcPriceMarkupBps == 0 ? FACTOR : dlcPriceMarkupBps;
        return baseRentFeeUSD * markup / FACTOR;
    }

    function getExtraRentFeeInUSD(string memory machineId, uint256 rentSeconds) public view returns (uint256) {
        uint256 rentMinutes = rentSeconds / 60;

        uint256 fee = stakingContract.getMachineExtraRentFee(machineId) * rentMinutes;
        if (fee == 0) {
            return 0;
        }

        return fee;
    }

    function getExtraRentFeeInPoint(string memory machineId, uint256 rentSeconds) public view returns (uint256) {
        // Reorder to avoid overflow: (feeUSD * 1e18 * 1000) / 1e6 = feeUSD * 1e15
        // But do division first to prevent overflow: feeUSD * 1e18 / 1e6 * 1000 = feeUSD * 1e15
        uint256 feeUSD = getExtraRentFeeInUSD(machineId, rentSeconds);
        return feeUSD * 1e15;
    }

    function getExtraRentFee(string memory machineId, uint256 rentSeconds) public view returns (uint256) {
        uint256 dlcUSDPrice = getTokenPrice();
        uint256 fee = getExtraRentFeeInUSD(machineId, rentSeconds);
        uint256 baseRentFeeDLC = 1e18 * fee / dlcUSDPrice;
        // v13: 应用 DLC 价格加成 (dlcPriceMarkupBps==0 视为 FACTOR 不涨, 避免升级窗口期归零)
        uint256 markup = dlcPriceMarkupBps == 0 ? FACTOR : dlcPriceMarkupBps;
        return baseRentFeeDLC * markup / FACTOR;
    }

    function inRentWhiteList(string calldata machineId) public view returns (bool) {
        if (stakingContract.isPersonalMachine(machineId)) {
            return true;
        }
        return rentWhitelist[machineId];
    }

    function setRentingWhitelist(string[] calldata machineIds, bool isAdd) external {
        require(adminsToSetRentWhiteList[msg.sender], "has no permission to set renting whitelist");
        for (uint256 i = 0; i < machineIds.length; i++) {
            bool current = rentWhitelist[machineIds[i]];
            if (current != isAdd) {
                rentWhitelist[machineIds[i]] = isAdd;
                if (isAdd) {
                    rentWhitelistCount++;
                } else {
                    if (rentWhitelistCount > 0) rentWhitelistCount--;
                }
            }
        }
    }

    function setAdminsToAddRentWhiteList(address[] calldata admins) external onlyOwner {
        for (uint256 i = 0; i < admins.length; i++) {
            adminsToSetRentWhiteList[admins[i]] = true;
        }
    }

    // v18 [2026-12-26]: 原来只能加不能删, 换下来的旧钱包(含私钥泄露过的)一直能下架机器、0 积分包月租 30 天。
    function removeAdminsFromRentWhiteList(address[] calldata admins) external onlyOwner {
        for (uint256 i = 0; i < admins.length; i++) {
            delete adminsToSetRentWhiteList[admins[i]];
            emit RentWhiteListAdminRemoved(admins[i]);
        }
    }

    function rentMachine(string calldata machineId, uint256 rentSeconds) external {
        _rentMachine(msg.sender, msg.sender, machineId, rentSeconds);
    }

    function rentMachineV2(string calldata machineId, uint256 rentSeconds) external {
        _rentMachineV2(msg.sender, msg.sender, machineId, rentSeconds);
    }

    function rentProxyMachineV2(address renter, string calldata machineId, uint256 rentSeconds) external {
        require(msg.sender != renter, RenterAndPayerIsSame());
        _rentMachineV2(msg.sender, renter, machineId, rentSeconds);
    }

    function rentProxyMachineMonthly(address renter, string calldata machineId, uint256 pointAmount) external {
        require(adminsToSetRentWhiteList[msg.sender], "not monthly rent admin");
        require(msg.sender != renter, RenterAndPayerIsSame());
        _rentMachineMonthly(msg.sender, renter, machineId, pointAmount);
    }

    function rentProxyMachine(address renter, string calldata machineId, uint256 rentSeconds) external {
        require(msg.sender != renter, RenterAndPayerIsSame());
        _rentMachine(msg.sender, renter, machineId, rentSeconds);
    }

    function _rentMachine(address payer, address renter, string calldata machineId, uint256 rentSeconds) internal {
        require(inRentWhiteList(machineId), NotValidMachineId());
        require(rentSeconds >= 10 minutes && rentSeconds <= 10 hours, InvalidRentDuration(rentSeconds));
        require(canRent(machineId), MachineCanNotRent());

        (address machineHolder,,, uint256 endAtTimestamp,,,,) = stakingContract.getMachineInfo(machineId);
        require(block.timestamp + rentSeconds < endAtTimestamp, RenTimeCannotOverMachineUnstakeTime());
        uint256 rewardDuration = stakingContract.getRewardDuration();
        (,, uint256 rewardEndAt) = stakingContract.getGlobalState();
        require(rewardEndAt > rewardDuration, RewardNotStart());
        require(rewardEndAt > block.timestamp, RewardNotStart());
        uint256 maxRentDuration = Math.min(Math.min(endAtTimestamp, rewardEndAt) - block.timestamp, rewardDuration);
        require(rentSeconds <= maxRentDuration, RentDurationTooLong(rentSeconds, maxRentDuration));
        bool isProxyRent = msg.sender != renter;
        require(msg.sender == payer, "invalid payer");
        machine2ProxyRented[machineId] = isProxyRent;
        if (isProxyRent){
            machine2ProxyRentPayer[machineId] = payer;
        }

        uint256 lastRentEndBlock = machineId2LastRentEndBlock[machineId];
        if (lastRentEndBlock != 0) {
            require(block.number > lastRentEndBlock + 30, MachineCanNotRentWithin100BlocksAfterLastRent());
        }

        (,, uint256 platformFeeRate) = stakingContract.getMachineConfig(machineId);

        uint256 baseRentFee = getBaseMachinePrice(machineId, rentSeconds);
        uint256 extraRentFee = getExtraRentFee(machineId, rentSeconds);
        uint256 platformFee = (baseRentFee + extraRentFee) * platformFeeRate / 100;
        uint256 totalRentFee = baseRentFee + extraRentFee + platformFee;
        require(feeToken.balanceOf(payer) >= totalRentFee, BalanceNotEnough());

        uint256 _now = block.timestamp;

        // save rent info
        lastRentId = getNextRentId();
        rentId2RentInfo[lastRentId] = RentInfo({
            stakeHolder: machineHolder,
            machineId: machineId,
            rentStatTime: _now,
            rentEndTime: _now + rentSeconds,
            renter: renter
        });
        machineId2RentId[machineId] = lastRentId;
        renter2RentIds[renter].push(lastRentId);

        FeeInfo memory feeInfo;
        feeInfo.baseFee = baseRentFee;
        feeInfo.extraFee = extraRentFee;
        feeInfo.platformFee = platformFee;
        feeInfo.isV1 = true;  // V1: extraFee 是 DLC
        rentId2FeeInfoInDLC[lastRentId] = feeInfo;

        SafeERC20.safeTransferFrom(feeToken, payer, address(this), totalRentFee);
        emit RentFee(lastRentId, msg.sender, baseRentFee, extraRentFee, platformFee);
        emit PayToContractOnRent(lastRentId, msg.sender, totalRentFee);

        // notify staking contract renting machine action happened
        stakingContract.rentMachine(machineId);

        emit RentMachine(machineHolder, lastRentId, machineId, block.timestamp + rentSeconds, renter, baseRentFee);
    }

    function _rentMachineV2(address payer, address renter, string calldata machineId, uint256 rentSeconds) internal {
        require(inRentWhiteList(machineId), NotValidMachineId());
        require(rentSeconds >= 10 minutes && rentSeconds <= 10 hours, InvalidRentDuration(rentSeconds));
        require(canRent(machineId), MachineCanNotRent());

        (address machineHolder,,, uint256 endAtTimestamp,,,,) = stakingContract.getMachineInfo(machineId);
        require(block.timestamp + rentSeconds < endAtTimestamp, RenTimeCannotOverMachineUnstakeTime());
        uint256 rewardDuration = stakingContract.getRewardDuration();
        (,, uint256 rewardEndAt) = stakingContract.getGlobalState();
        require(rewardEndAt > rewardDuration, RewardNotStart());
        require(rewardEndAt > block.timestamp, RewardNotStart());
        uint256 maxRentDuration = Math.min(Math.min(endAtTimestamp, rewardEndAt) - block.timestamp, rewardDuration);
        require(rentSeconds <= maxRentDuration, RentDurationTooLong(rentSeconds, maxRentDuration));
        bool isProxyRent = msg.sender != renter;
        require(msg.sender == payer, "invalid payer");
        machine2ProxyRented[machineId] = isProxyRent;
        if (isProxyRent){
            machine2ProxyRentPayer[machineId] = payer;
        }

        uint256 lastRentEndBlock = machineId2LastRentEndBlock[machineId];
        if (lastRentEndBlock != 0) {
            require(block.number > lastRentEndBlock + 30, MachineCanNotRentWithin100BlocksAfterLastRent());
        }

        (,, uint256 platformFeeRate) = stakingContract.getMachineConfig(machineId);

        uint256 baseRentFee = getBaseMachinePrice(machineId, rentSeconds);
        uint256 extraRentFee = getExtraRentFee(machineId, rentSeconds);
        uint256 extraRentFeeInPoint = getExtraRentFeeInPoint(machineId, rentSeconds);

        uint256 platformFee = (baseRentFee + extraRentFee) * platformFeeRate / 100;
        uint256 totalRentFee = baseRentFee + platformFee;
        require(feeToken.balanceOf(payer) >= totalRentFee, BalanceNotEnough());
        IERC20 pointToken = IERC20(address(0x9b09b4B7a748079DAd5c280dCf66428e48E38Cd6));
        require(pointToken.balanceOf(payer) >= extraRentFeeInPoint, PointNotEnough());

        uint256 _now = block.timestamp;

        // save rent info
        lastRentId = getNextRentId();
        rentId2RentInfo[lastRentId] = RentInfo({
            stakeHolder: machineHolder,
            machineId: machineId,
            rentStatTime: _now,
            rentEndTime: _now + rentSeconds,
            renter: renter
        });
        machineId2RentId[machineId] = lastRentId;
        renter2RentIds[renter].push(lastRentId);

        FeeInfo memory feeInfo;
        feeInfo.baseFee = baseRentFee;
        feeInfo.extraFee = extraRentFeeInPoint;
        feeInfo.platformFee = platformFee;
        // feeInfo.isV1 默认为 false，表示 V2: extraFee 是 Point Token
        rentId2FeeInfoInDLC[lastRentId] = feeInfo;

        SafeERC20.safeTransferFrom(feeToken, payer, address(this), totalRentFee);
        SafeERC20.safeTransferFrom(pointToken, payer, address(this), extraRentFeeInPoint);

        emit RentFee(lastRentId, msg.sender, baseRentFee, extraRentFee, platformFee);
        emit PayToContractOnRent(lastRentId, msg.sender, totalRentFee);

        // notify staking contract renting machine action happened
        stakingContract.rentMachine(machineId);

        emit RentMachine(machineHolder, lastRentId, machineId, block.timestamp + rentSeconds, renter, baseRentFee);
    }

    function _rentMachineMonthly(address payer, address renter, string calldata machineId, uint256 pointAmount) internal {
        uint256 rentSeconds = 30 days;
        require(inRentWhiteList(machineId), NotValidMachineId());
        require(canRent(machineId), MachineCanNotRent());

        (address machineHolder,,, uint256 endAtTimestamp,,,,) = stakingContract.getMachineInfo(machineId);
        require(block.timestamp + rentSeconds < endAtTimestamp, RenTimeCannotOverMachineUnstakeTime());

        require(msg.sender == payer, "invalid payer");
        machine2ProxyRented[machineId] = true;
        machine2ProxyRentPayer[machineId] = payer;
        machineId2IsMonthlyRent[machineId] = true;

        uint256 lastRentEndBlock = machineId2LastRentEndBlock[machineId];
        if (lastRentEndBlock != 0) {
            require(block.number > lastRentEndBlock + 30, MachineCanNotRentWithin100BlocksAfterLastRent());
        }

        uint256 _now = block.timestamp;

        lastRentId = getNextRentId();
        rentId2RentInfo[lastRentId] = RentInfo({
            stakeHolder: machineHolder,
            machineId: machineId,
            rentStatTime: _now,
            rentEndTime: _now + rentSeconds,
            renter: renter
        });
        machineId2RentId[machineId] = lastRentId;
        renter2RentIds[renter].push(lastRentId);

        // Monthly rental: platform deposits miner's share (5/6 of user payment) as Point tokens
        // baseFee=0 (no DLC burn), platformFee=0, extraFee=pointAmount (Point → machineHolder on endRent)
        // isV1=false by default → endRentMachine V2 path handles Point distribution correctly
        FeeInfo memory feeInfo;
        feeInfo.extraFee = pointAmount;
        rentId2FeeInfoInDLC[lastRentId] = feeInfo;

        if (pointAmount > 0) {
            IERC20 pointToken = IERC20(address(0x9b09b4B7a748079DAd5c280dCf66428e48E38Cd6));
            SafeERC20.safeTransferFrom(pointToken, payer, address(this), pointAmount);
        }

        // notify staking contract
        stakingContract.rentMachine(machineId);

        emit RentMachine(machineHolder, lastRentId, machineId, _now + rentSeconds, renter, 0);
    }

    function proxyRenewRent(address renter, string memory machineId, uint256 additionalRentSeconds) external {
        _renewRent(renter, machineId, additionalRentSeconds);
    }

    function renewRent(string memory machineId, uint256 additionalRentSeconds) external {
        _renewRent(msg.sender, machineId, additionalRentSeconds);
    }

    function proxyRenewRentV2(address renter, string memory machineId, uint256 additionalRentSeconds) external {
        _renewRentV2(renter, machineId, additionalRentSeconds);
    }

    function renewRentV2(string memory machineId, uint256 additionalRentSeconds) external {
        _renewRentV2(msg.sender, machineId, additionalRentSeconds);
    }

    function _renewRent(address renter, string memory machineId, uint256 additionalRentSeconds) internal {
        uint256 rentId = machineId2RentId[machineId];
        require(rentId2RentInfo[rentId].rentEndTime > block.timestamp, RentEnd());
        require(rentId2RentInfo[rentId].renter == renter, NotRenter());
        require(isRented(machineId), MachineNotRented());
        require(rentId2FeeInfoInDLC[rentId].isV1, "V1 renew on V2 rental forbidden");
        require(
            additionalRentSeconds >= 10 minutes && additionalRentSeconds <= 10 hours,
            InvalidRentDuration(additionalRentSeconds)
        );

        (,,, uint256 endAtTimestamp,,,,) = stakingContract.getMachineInfo(machineId);
        (,, uint256 rewardEndAt) = stakingContract.getGlobalState();
        uint256 minEndTime = Math.min(endAtTimestamp, rewardEndAt);
        require(minEndTime > block.timestamp, "machine or reward period expired");
        uint256 maxRentDuration =
                            Math.min(minEndTime - block.timestamp, stakingContract.getRewardDuration());

        require(
            rentId2RentInfo[rentId].rentEndTime + additionalRentSeconds < endAtTimestamp,
            RenTimeCannotOverMachineUnstakeTime()
        );

        // [v14] 续租付款方收紧: proxy 租约(平台垫付)的续租只能由记录的 machine2ProxyRentPayer(平台)发起;
        //   非 proxy(直租)只能由租客本人续租。保证 proxy 机器上每笔续租付款方恒为平台 → endRentMachineV2 提前
        //   退租 pro-rata 退给 machine2ProxyRentPayer 永远正确(修复 endRent 退款错向 MEDIUM), 且二轮 CRITICAL
        //   (proxy 机器上租客自付续租被撤却退给平台=盗款)结构上不可能。后端续租恒从原 rent_payer_wallet 发起(实测),
        //   不受影响。
        if (machine2ProxyRented[machineId]) {
            // [v15] 放宽(免注册表零维护): proxy 续租只需"不是租客本人"即可——任意平台钱包(活跃/退役/未来新增)都能续,
            //   无需注册。唯一目的=防租客自付续租使 seg.payer=租客→clawback 撤销退给租客=盗平台款; 挡住租客即堵死。
            //   第三方乱续需自掏垫款且无利可图(uncollected 时 clawback 把垫款退回其本人), 无害。renter 参数已被上方
            //   `require(rentInfo.renter == renter)` 锚定为真实租客, 故 msg.sender != renter 不可绕过。
            require(msg.sender != renter, "renter cannot self-renew proxy rental");
        } else {
            require(msg.sender == renter, NotProxyRentingMachine());
        }

        uint256 newRentDuration = rentId2RentInfo[rentId].rentEndTime - block.timestamp + additionalRentSeconds;
        require(newRentDuration <= maxRentDuration, RentDurationTooLong(newRentDuration, maxRentDuration));

        (,, uint256 platformFeeRate) = stakingContract.getMachineConfig(machineId);

        uint256 baseRentFee = getBaseMachinePrice(machineId, additionalRentSeconds);
        uint256 extraRentFee = getExtraRentFee(machineId, additionalRentSeconds);
        uint256 platformFee = (baseRentFee + extraRentFee) * platformFeeRate / 100;
        uint256 additionalRentFeeInFact = baseRentFee + extraRentFee + platformFee;
        require(feeToken.balanceOf(msg.sender) >= additionalRentFeeInFact, BalanceNotEnough());

        // Update rent end time
        rentId2RentInfo[rentId].rentEndTime += additionalRentSeconds;

        FeeInfo storage feeInfo = rentId2FeeInfoInDLC[rentId];
        feeInfo.baseFee += baseRentFee;
        feeInfo.extraFee += extraRentFee;
        feeInfo.platformFee += platformFee;

        SafeERC20.safeTransferFrom(feeToken, msg.sender, address(this), platformFee + extraRentFee + baseRentFee);

        (address machineHolder,) = getMachineHolderAndCalcPoint(machineId);

        // update total burned amount
        stakingContract.renewRentMachine(machineId, additionalRentFeeInFact);
        emit RenewRent(machineHolder, machineId, rentId, additionalRentSeconds, additionalRentFeeInFact, renter);
    }


    function _renewRentV2(address renter, string memory machineId, uint256 additionalRentSeconds) internal {
        uint256 rentId = machineId2RentId[machineId];
        require(rentId2RentInfo[rentId].rentEndTime > block.timestamp, RentEnd());
        require(rentId2RentInfo[rentId].renter == renter, NotRenter());
        require(isRented(machineId), MachineNotRented());
        require(!rentId2FeeInfoInDLC[rentId].isV1, "V2 renew on V1 rental forbidden");
        require(
            additionalRentSeconds >= 10 minutes && additionalRentSeconds <= 10 hours,
            InvalidRentDuration(additionalRentSeconds)
        );

        (,,, uint256 endAtTimestamp,,,,) = stakingContract.getMachineInfo(machineId);
        (,, uint256 rewardEndAt) = stakingContract.getGlobalState();
        uint256 minEndTime = Math.min(endAtTimestamp, rewardEndAt);
        require(minEndTime > block.timestamp, "machine or reward period expired");
        uint256 maxRentDuration =
            Math.min(minEndTime - block.timestamp, stakingContract.getRewardDuration());

        require(
            rentId2RentInfo[rentId].rentEndTime + additionalRentSeconds < endAtTimestamp,
            RenTimeCannotOverMachineUnstakeTime()
        );

        // [v14] 续租付款方收紧: proxy 租约(平台垫付)的续租只能由记录的 machine2ProxyRentPayer(平台)发起;
        //   非 proxy(直租)只能由租客本人续租。保证 proxy 机器上每笔续租付款方恒为平台 → endRentMachineV2 提前
        //   退租 pro-rata 退给 machine2ProxyRentPayer 永远正确(修复 endRent 退款错向 MEDIUM), 且二轮 CRITICAL
        //   (proxy 机器上租客自付续租被撤却退给平台=盗款)结构上不可能。后端续租恒从原 rent_payer_wallet 发起(实测),
        //   不受影响。
        if (machine2ProxyRented[machineId]) {
            // [v15] 放宽(免注册表零维护): proxy 续租只需"不是租客本人"即可——任意平台钱包(活跃/退役/未来新增)都能续,
            //   无需注册。唯一目的=防租客自付续租使 seg.payer=租客→clawback 撤销退给租客=盗平台款; 挡住租客即堵死。
            //   第三方乱续需自掏垫款且无利可图(uncollected 时 clawback 把垫款退回其本人), 无害。renter 参数已被上方
            //   `require(rentInfo.renter == renter)` 锚定为真实租客, 故 msg.sender != renter 不可绕过。
            require(msg.sender != renter, "renter cannot self-renew proxy rental");
        } else {
            require(msg.sender == renter, NotProxyRentingMachine());
        }

        uint256 newRentDuration = rentId2RentInfo[rentId].rentEndTime - block.timestamp + additionalRentSeconds;
        require(newRentDuration <= maxRentDuration, RentDurationTooLong(newRentDuration, maxRentDuration));

        (,, uint256 platformFeeRate) = stakingContract.getMachineConfig(machineId);

        uint256 baseRentFee = getBaseMachinePrice(machineId, additionalRentSeconds);
        uint256 extraRentFee = getExtraRentFee(machineId, additionalRentSeconds);
        uint256 platformFee = (baseRentFee + extraRentFee) * platformFeeRate / 100;
        uint256 extraRentFeeInPoint = getExtraRentFeeInPoint(machineId, additionalRentSeconds);

        uint256 additionalRentFeeInFact = baseRentFee + platformFee;
        require(feeToken.balanceOf(msg.sender) >= additionalRentFeeInFact, BalanceNotEnough());

        // Update rent end time
        rentId2RentInfo[rentId].rentEndTime += additionalRentSeconds;

        FeeInfo storage feeInfo = rentId2FeeInfoInDLC[rentId];
        feeInfo.baseFee += baseRentFee;
        feeInfo.extraFee += extraRentFeeInPoint;
        feeInfo.platformFee += platformFee;

        // [v14] 记录本笔续租的 escrow 台账(秒数+各 fee+付款方), 供 adminReverseUnpaidRenewal 精确撤销未付款续租。
        // payer=msg.sender 记录真实付款方: proxy 续租=平台垫付方; 租客自付续租(renewRentV2)=租客本人。撤销按此退款,
        // 杜绝"租客自付的续租被撤销却退给平台"的盗款(二轮审计 CRITICAL)。
        rentId2RenewalSegments[rentId].push(RenewalSegment({
            rentSeconds: additionalRentSeconds,
            baseFee: baseRentFee,
            platformFee: platformFee,
            extraFee: extraRentFeeInPoint,
            payer: msg.sender,
            consumed: false
        }));
        // [v15] emit 本笔的真实链上 index, 供链下精确记账 + clawback 按 index 精确撤销(不靠数组位置推断)。
        emit RenewalSegmentRecorded(rentId, rentId2RenewalSegments[rentId].length - 1, msg.sender, additionalRentSeconds);

        SafeERC20.safeTransferFrom(feeToken, msg.sender, address(this), platformFee + baseRentFee);
        IERC20 pointToken = IERC20(address(0x9b09b4B7a748079DAd5c280dCf66428e48E38Cd6));
        SafeERC20.safeTransferFrom(pointToken, msg.sender, address(this), extraRentFeeInPoint);
        (address machineHolder,) = getMachineHolderAndCalcPoint(machineId);

        // update total burned amount
        stakingContract.renewRentMachine(machineId, additionalRentFeeInFact);
        emit RenewRent(machineHolder, machineId, rentId, additionalRentSeconds, additionalRentFeeInFact, renter);
    }

    function endRentMachineV2(string calldata machineId) external nonReentrant {
        uint256 rentId = machineId2RentId[machineId];
        RentInfo memory rentInfo = rentId2RentInfo[rentId];
        bool isProxyRenting = machine2ProxyRented[machineId];
        address payer = machine2ProxyRentPayer[machineId];
        if (msg.sender != rentInfo.renter && msg.sender != payer) {
            require(rentInfo.rentEndTime <= block.timestamp, RentNotEnd());
        } else {
            if (isProxyRenting){
                require(payer != address(0), "proxy rent payer is zero address");
            }else{
                payer = msg.sender;
            }
        }
        machine2ProxyRented[machineId] = false;
        require(rentInfo.rentEndTime > 0, RentingNotExist());

        (address machineHolder,) = getMachineHolderAndCalcPoint(machineId);

        FeeInfo memory feeInfo = rentId2FeeInfoInDLC[rentId];

        IERC20 pointToken = IERC20(address(0x9b09b4B7a748079DAd5c280dCf66428e48E38Cd6));
        uint256 pointTokenBalance = pointToken.balanceOf(address(this));

        // 计算实际可用的 Point Token（取记录值和实际余额的较小值）
        uint256 availablePointToken = feeInfo.extraFee > pointTokenBalance ? pointTokenBalance : feeInfo.extraFee;

        uint256 _now = block.timestamp;
        uint256 paybackExtraFee = 0;
        if (_now < rentInfo.rentEndTime) {
            uint256 rentDuration = rentInfo.rentEndTime - rentInfo.rentStatTime;
            uint256 usedDuration = _now - rentInfo.rentStatTime;

            uint256 totalRentDLCFee = feeInfo.baseFee + feeInfo.platformFee;

            // 使用乘法优先避免精度损失: (value * usedDuration) / rentDuration
            uint256 usedBaseFee = (feeInfo.baseFee * usedDuration) / rentDuration;
            uint256 usedExtraRentFee = (availablePointToken * usedDuration) / rentDuration;
            uint256 usedPlatformFee = (feeInfo.platformFee * usedDuration) / rentDuration;

            paybackExtraFee = availablePointToken - usedExtraRentFee;
            uint256 payBackDLCFee = totalRentDLCFee - usedBaseFee - usedPlatformFee;

            feeInfo.baseFee = usedBaseFee;
            feeInfo.extraFee = usedExtraRentFee;
            feeInfo.platformFee = usedPlatformFee;

            if (payBackDLCFee > 0) {
                SafeERC20.safeTransfer(feeToken, payer, payBackDLCFee);
                emit PayBackFee(machineId, rentId, payer, payBackDLCFee);
            }
            if (paybackExtraFee > 0) {
                SafeERC20.safeTransfer(pointToken, payer, paybackExtraFee);
                emit PayBackPointFee(machineId, rentId, payer, paybackExtraFee);
            }

            emit RentTime(rentDuration, usedDuration);
        } else {
            // 租期已结束，全部可用的 extraFee 给 machineHolder
            feeInfo.extraFee = availablePointToken;
        }

        if (feeInfo.baseFee > 0) {
            feeToken.approve(address(this), feeInfo.baseFee);
            feeToken.burnFrom(address(this), feeInfo.baseFee);
            emit BurnedFee(machineId, lastRentId, block.timestamp, feeInfo.baseFee, rentInfo.renter, 1);
            totalBurnedAmount += feeInfo.baseFee;
        }

        if (feeInfo.extraFee > 0) {
            // [v12 PayoutWallet] DLP 租金发到矿工自定义 payout
            SafeERC20.safeTransfer(pointToken, _getPayoutFor(machineHolder), feeInfo.extraFee);
            emit ExtraRentFeeTransfer(machineHolder, lastRentId, feeInfo.extraFee);
        }
        if (feeInfo.platformFee > 0) {
            distributePlatformFee(rentId, machineId, feeInfo.platformFee);
        }

        stakingContract.endRentMachine(machineId, feeInfo.baseFee, feeInfo.extraFee);
        machineId2LastRentEndBlock[machineId] = block.number;

        // 状态删除放在最后
        delete rentId2RentInfo[rentId];
        delete machineId2RentId[machineId];
        delete machineId2IsMonthlyRent[machineId];
        delete rentId2FeeInfoInDLC[rentId];
        emit EndRentMachine(machineHolder, rentId, machineId, rentInfo.rentEndTime, rentInfo.renter);
    }


    function endRentMachine(string calldata machineId) external nonReentrant {
        uint256 rentId = machineId2RentId[machineId];
        RentInfo memory rentInfo = rentId2RentInfo[rentId];
        bool isProxyRenting = machine2ProxyRented[machineId];
        address payer = machine2ProxyRentPayer[machineId];
        if (msg.sender != rentInfo.renter && msg.sender != payer) {
            require(rentInfo.rentEndTime <= block.timestamp, RentNotEnd());
        } else {
            if (isProxyRenting){
                require(payer != address(0), "proxy rent payer is zero address");
            }else{
                payer = msg.sender;
            }
        }
        machine2ProxyRented[machineId] = false;
        require(rentInfo.rentEndTime > 0, RentingNotExist());

        (address machineHolder,) = getMachineHolderAndCalcPoint(machineId);

        FeeInfo memory feeInfo = rentId2FeeInfoInDLC[rentId];

        uint256 _now = block.timestamp;

        // V1 租用: extraFee 是 DLC; V2 租用: extraFee 是 Point Token
        if (!feeInfo.isV1) {
            // V2 (或旧数据默认): extraFee 是 Point Token
            IERC20 pointToken = IERC20(address(0x9b09b4B7a748079DAd5c280dCf66428e48E38Cd6));
            uint256 pointTokenBalance = pointToken.balanceOf(address(this));
            uint256 availablePointToken = feeInfo.extraFee > pointTokenBalance ? pointTokenBalance : feeInfo.extraFee;

            if (_now < rentInfo.rentEndTime) {
                uint256 rentDuration = rentInfo.rentEndTime - rentInfo.rentStatTime;
                uint256 usedDuration = _now - rentInfo.rentStatTime;

                uint256 usedBaseFee = (feeInfo.baseFee * usedDuration) / rentDuration;
                uint256 usedExtraRentFee = (availablePointToken * usedDuration) / rentDuration;
                uint256 usedPlatformFee = (feeInfo.platformFee * usedDuration) / rentDuration;

                uint256 paybackExtraFee = availablePointToken - usedExtraRentFee;
                uint256 payBackDLCFee = (feeInfo.baseFee - usedBaseFee) + (feeInfo.platformFee - usedPlatformFee);

                feeInfo.baseFee = usedBaseFee;
                feeInfo.extraFee = usedExtraRentFee;
                feeInfo.platformFee = usedPlatformFee;

                if (payBackDLCFee > 0) {
                    SafeERC20.safeTransfer(feeToken, payer, payBackDLCFee);
                    emit PayBackFee(machineId, rentId, payer, payBackDLCFee);
                }
                if (paybackExtraFee > 0) {
                    SafeERC20.safeTransfer(pointToken, payer, paybackExtraFee);
                    emit PayBackPointFee(machineId, rentId, payer, paybackExtraFee);
                }

                emit RentTime(rentDuration, usedDuration);
            } else {
                feeInfo.extraFee = availablePointToken;
            }

            // 销毁 baseFee
            if (feeInfo.baseFee > 0) {
                feeToken.approve(address(this), feeInfo.baseFee);
                feeToken.burnFrom(address(this), feeInfo.baseFee);
                emit BurnedFee(machineId, rentId, block.timestamp, feeInfo.baseFee, rentInfo.renter, 1);
                totalBurnedAmount += feeInfo.baseFee;
            }

            // extraFee (Point Token) 转给机器持有者
            if (feeInfo.extraFee > 0) {
                // [v12 PayoutWallet] DLP 租金发到矿工自定义 payout
                SafeERC20.safeTransfer(pointToken, _getPayoutFor(machineHolder), feeInfo.extraFee);
                emit ExtraRentFeeTransfer(machineHolder, rentId, feeInfo.extraFee);
            }
        } else {
            // V1 (isV1 = true): extraFee 是 DLC
            if (_now < rentInfo.rentEndTime) {
                uint256 rentDuration = rentInfo.rentEndTime - rentInfo.rentStatTime;
                uint256 usedDuration = _now - rentInfo.rentStatTime;

                uint256 usedBaseFee = (feeInfo.baseFee * usedDuration) / rentDuration;
                uint256 usedExtraRentFee = (feeInfo.extraFee * usedDuration) / rentDuration;
                uint256 usedPlatformFee = (feeInfo.platformFee * usedDuration) / rentDuration;

                uint256 paybackExtraFee = feeInfo.extraFee - usedExtraRentFee;
                uint256 payBackDLCFee = (feeInfo.baseFee - usedBaseFee) + (feeInfo.platformFee - usedPlatformFee) + paybackExtraFee;

                feeInfo.baseFee = usedBaseFee;
                feeInfo.extraFee = usedExtraRentFee;
                feeInfo.platformFee = usedPlatformFee;

                if (payBackDLCFee > 0) {
                    SafeERC20.safeTransfer(feeToken, payer, payBackDLCFee);
                    emit PayBackFee(machineId, rentId, payer, payBackDLCFee);
                }

                emit RentTime(rentDuration, usedDuration);
            }

            // 销毁 baseFee
            if (feeInfo.baseFee > 0) {
                feeToken.approve(address(this), feeInfo.baseFee);
                feeToken.burnFrom(address(this), feeInfo.baseFee);
                emit BurnedFee(machineId, rentId, block.timestamp, feeInfo.baseFee, rentInfo.renter, 1);
                totalBurnedAmount += feeInfo.baseFee;
            }

            // extraFee (DLC) 转给机器持有者
            if (feeInfo.extraFee > 0) {
                // [v12 PayoutWallet] DLC 租金发到矿工自定义 payout (V1 legacy 路径)
                SafeERC20.safeTransfer(feeToken, _getPayoutFor(machineHolder), feeInfo.extraFee);
                emit ExtraRentFeeTransfer(machineHolder, rentId, feeInfo.extraFee);
            }
        }

        // platformFee 分配
        if (feeInfo.platformFee > 0) {
            distributePlatformFee(rentId, machineId, feeInfo.platformFee);
        }

        stakingContract.endRentMachine(machineId, feeInfo.baseFee, feeInfo.extraFee);
        machineId2LastRentEndBlock[machineId] = block.number;

        // 状态删除放在最后
        delete rentId2RentInfo[rentId];
        delete machineId2RentId[machineId];
        delete machineId2IsMonthlyRent[machineId];
        delete rentId2FeeInfoInDLC[rentId];
        emit EndRentMachine(machineHolder, rentId, machineId, rentInfo.rentEndTime, rentInfo.renter);
    }

    function getMachineHolderAndCalcPoint(string memory machineId) public view returns (address, uint256) {
        (address holder, uint256 calcPoint,,,,,,) = stakingContract.getMachineInfo(machineId);
        return (holder, calcPoint);
    }

    function reportMachineFault(string calldata machineId, uint256 reserveAmount) external {
        require(reserveAmount == REPORT_RESERVE_AMOUNT, ReserveAmountForReportShouldBe10000());

        uint256 rentId = machineId2RentId[machineId];
        RentInfo memory rentInfo = rentId2RentInfo[rentId];
        require(rentInfo.renter == msg.sender, NotRenter());
        require(rentInfo.rentEndTime >= block.timestamp, RentEnd());

        SafeERC20.safeTransferFrom(feeToken, msg.sender, address(this), REPORT_RESERVE_AMOUNT);
        machineId2SlashInfo[rentInfo.machineId] = newSlashInfo(
            rentInfo.stakeHolder,
            rentInfo.machineId,
            SLASH_AMOUNT,
            rentInfo.rentStatTime,
            rentInfo.rentEndTime,
            block.timestamp - rentInfo.rentStatTime,
            SlashType.RenterReport,
            rentInfo.renter
        );
        pendingSlashMachineIds.push(rentInfo.machineId);
        emit ReportMachineFault(rentId, rentInfo.machineId, msg.sender);
    }

    function newSlashInfo(
        address slasher,
        string memory machineId,
        uint256 slashAmount,
        uint256 rentStartAt,
        uint256 rentEndAt,
        uint256 rentDuration,
        SlashType slashType,
        address renter
    ) internal view returns (SlashInfo memory) {
        SlashInfo memory slashInfo = SlashInfo({
            stakeHolder: slasher,
            machineId: machineId,
            slashAmount: slashAmount,
            rentStartAtTimestamp: rentStartAt,
            rentEndAtTimestamp: rentEndAt,
            rentedDurationSeconds: rentDuration,
            renter: renter,
            slashType: slashType,
            createdAt: block.timestamp,
            paid: false
        });
        return slashInfo;
    }

    function addSlashInfoAndReport(SlashInfo memory slashInfo) internal {
        machineId2SlashInfos[slashInfo.machineId].push(slashInfo);
        machineId2UnpaidSlashCount[slashInfo.machineId]++;
        machineId2LastSlashTimestamp[slashInfo.machineId] = block.timestamp;
        stakingContract.reportMachineFault(slashInfo.machineId, slashInfo.renter);
    }

    /// @notice 轻量惩罚版本：记录 slash 信息，但调用 NFTStaking 的轻量惩罚（不解质押）
    function addSlashInfoAndReportLight(SlashInfo memory slashInfo) internal {
        machineId2SlashInfos[slashInfo.machineId].push(slashInfo);
        machineId2UnpaidSlashCount[slashInfo.machineId]++;
        machineId2LastSlashTimestamp[slashInfo.machineId] = block.timestamp;
        stakingContract.reportMachineFaultLight(slashInfo.machineId, slashInfo.renter);
    }

    function approveMachineFaultReporting(string calldata machineId) external onlyApproveAdmins {
        require(machineId2SlashInfo[machineId].renter != address(0x0), ReportedMachineNotFound());

        require(pendingSlashMachineId2ApprovedAdmins[machineId][msg.sender] != Vote.Finished, VoteFinished());
        pendingSlashMachineId2ApprovedAdmins[machineId][msg.sender] = Vote.Yes;
        emit ApprovedReport(machineId, msg.sender);
        pendingSlashMachineId2ApprovedCount[machineId] += 1;
        if (pendingSlashMachineId2ApprovedCount[machineId] >= voteThreshold) {
            SlashInfo memory slashInfo = machineId2SlashInfo[machineId];
            addSlashInfoAndReport(slashInfo);

            removeValueOfStringArray(machineId, pendingSlashMachineIds);
            delete machineId2SlashInfo[machineId];
            delete pendingSlashMachineId2ApprovedCount[machineId];

            for (uint8 i = 0; i < adminsToApprove.length; i++) {
                pendingSlashMachineId2ApprovedAdmins[machineId][adminsToApprove[i]] = Vote.Finished;
            }

            SafeERC20.safeTransfer(feeToken, slashInfo.renter, REPORT_RESERVE_AMOUNT);
            emit ExecuteReport(machineId, Vote.Yes);
        }
    }

    function rejectMachineFaultReporting(string calldata machineId) external onlyApproveAdmins {
        require(machineId2SlashInfo[machineId].renter != address(0), ReportedMachineNotFound());

        require(pendingSlashMachineId2ApprovedAdmins[machineId][msg.sender] != Vote.Finished, VoteFinished());
        pendingSlashMachineId2ApprovedAdmins[machineId][msg.sender] = Vote.No;
        pendingSlashMachineId2RefuseCount[machineId] += 1;
        emit RefusedReport(machineId, msg.sender);
        if (pendingSlashMachineId2RefuseCount[machineId] >= voteThreshold) {
            removeValueOfStringArray(machineId, pendingSlashMachineIds);
            delete machineId2SlashInfo[machineId];
            delete pendingSlashMachineId2ApprovedCount[machineId];

            for (uint8 i = 0; i < adminsToApprove.length; i++) {
                pendingSlashMachineId2ApprovedAdmins[machineId][adminsToApprove[i]] = Vote.Finished;
            }

            uint256 amountPerAdmin = REPORT_RESERVE_AMOUNT / adminsToApprove.length;
            for (uint256 i = 0; i < adminsToApprove.length; i++) {
                if (adminsToApprove[i] == address(0)) {
                    continue;
                }
                SafeERC20.safeTransfer(feeToken, adminsToApprove[i], amountPerAdmin);
            }

            delete machineId2SlashInfo[machineId];
            delete pendingSlashMachineId2RefuseCount[machineId];

            emit ExecuteReport(machineId, Vote.No);
        }
    }

    function version() external pure returns (uint256) {
        return 18;
    }

    /// @notice v17: 设置推价钱包。0=停用推价(无人可推)。
    function setPriceSetter(address addr) external onlyOwner {
        emit PriceSetterSet(priceSetter, addr);
        priceSetter = addr;
    }

    /// @notice v17: DLC 价地板(1e6=1 USD)。0=关。
    function setMinTokenPrice(uint256 price) external onlyOwner {
        minTokenPrice = price;
        emit MinTokenPriceSet(price);
    }

    /// @notice v17: 单次推价偏离熔断倍数。0=关。
    function setPriceMaxDeviationX(uint256 x) external onlyOwner {
        priceMaxDeviationX = x;
        emit PriceMaxDeviationXSet(x);
    }

    /// @notice v16: 设置推送价最大有效期(秒)。0=不启用。超龄则 getTokenPrice 回退 oracle, 防喂价 cron 死后用陈旧价烧错钱。
    function setMaxPriceAge(uint256 v) external onlyOwner {
        maxPriceAge = v;
    }

    /// @dev [v12 PayoutWallet] 跨合约查矿工 payout (NFTStaking 是 source of truth)
    ///      gas ~2300 (staticcall + SLOAD)
    ///      失败兜底发 stakeHolder, 不阻塞 endRent
    function _getPayoutFor(address stakeHolder) internal returns (address) {
        try IStakingContract(address(stakingContract)).getPayoutFor(stakeHolder) returns (address payout) {
            return payout == address(0) ? stakeHolder : payout;
        } catch {
            emit PayoutLookupFailed(stakeHolder);
            return stakeHolder;
        }
    }

    /// @notice 校准白名单计数器（onlyOwner，可重复调用）
    function setWhitelistCount(uint256 count) external onlyOwner {
        rentWhitelistCount = count;
    }

    /// @notice v13: 设置 DLC 租赁价格加成系数（onlyOwner）。仅影响 DLC 计价，不影响积分路径。
    /// @param bps 加成 basis points：FACTOR(10000)=不涨，10600=+6%。范围限定 [FACTOR, FACTOR*2]=[100%,200%]，
    ///        防止误设为 0（会被 getter 当作不涨）或设得过高。升级后调 setDlcPriceMarkupBps(10600) 即生效 +6%。
    function setDlcPriceMarkupBps(uint256 bps) external onlyOwner {
        require(bps >= FACTOR && bps <= FACTOR * 2, "markup out of range");
        uint256 oldBps = dlcPriceMarkupBps;
        dlcPriceMarkupBps = bps;
        emit DlcPriceMarkupUpdated(oldBps, bps);
    }

    /// @notice v15: 设置/轮换 clawback 专用低权限运维钱包（onlyOwner）。设 address(0) = kill-switch, 立即收回授权,
    ///         此后只有 owner 能 clawback。该钱包只能调 adminReverseUnpaidRenewal(退款固定发回 seg.payer 平台方),
    ///         不能改任何其他状态/资金/升级权 → 授予安全。
    function setClawbackAdmin(address addr) external onlyOwner {
        address old = clawbackAdmin;
        clawbackAdmin = addr;
        emit ClawbackAdminUpdated(old, addr);
    }

    /// @notice v6 升级初始化：同步已有未赔付 slash 的计数器
    /// @param machineIds 已知有未赔付 slash 的 machineId 列表（由链下脚本扫描得出）
    function initializeV6(string[] calldata machineIds) external reinitializer(6) {
        for (uint256 i = 0; i < machineIds.length; i++) {
            SlashInfo[] storage infos = machineId2SlashInfos[machineIds[i]];
            uint256 count = 0;
            for (uint256 j = 0; j < infos.length; j++) {
                if (!infos[j].paid) {
                    count++;
                }
            }
            machineId2UnpaidSlashCount[machineIds[i]] = count;
        }
    }

    function hasUnpaidSlash(string memory machineId) external view returns (bool) {
        return machineId2UnpaidSlashCount[machineId] > 0;
    }

    function payPendingSlash(string calldata machineId) external nonReentrant {
        require(machineId2UnpaidSlashCount[machineId] > 0, NoUnpaidSlash());
        SlashInfo[] storage infos = machineId2SlashInfos[machineId];
        for (uint256 i = 0; i < infos.length; i++) {
            if (!infos[i].paid) {
                SafeERC20.safeTransferFrom(IERC20(address(feeToken)), msg.sender, infos[i].renter, infos[i].slashAmount);
                infos[i].paid = true;
                machineId2UnpaidSlashCount[machineId]--;
                emit SlashPaidByStakeHolder(machineId, msg.sender, infos[i].renter, infos[i].slashAmount);
                emit PaidSlash(machineId);
            }
        }
        // 全部赔付后清零，表示机器恢复正常状态
        if (machineId2UnpaidSlashCount[machineId] == 0) {
            machineId2LastSlashTimestamp[machineId] = 0;
        }
    }

    function getTotalBurnedRentFee() public view returns (uint256) {
        return totalBurnedAmount;
    }

    function getRentedGPUCountOfStakeHolder(address stakeHolder) public view returns (uint256) {
        return stakeHolder2RentGPUInfo[stakeHolder].rentedGPUCount;
    }

    function getTotalRentedGPUCount() public view returns (uint256) {
        return rentGPUInfo.rentedGPUCount;
    }

    function isRented(string memory machineId) public view returns (bool) {
        uint256 rentId = machineId2RentId[machineId];
        RentInfo memory rentInfo = rentId2RentInfo[rentId];
        if (rentInfo.renter != address(0)) {
            return true;
        }
        uint256 lastRentEndBlock = machineId2LastRentEndBlock[machineId];
        if (lastRentEndBlock > 0) {
            return block.number <= lastRentEndBlock + 30;
        }
        return false;
    }

    function getRenter(string calldata machineId) public view returns (address) {
        uint256 rentId = machineId2RentId[machineId];
        address renter = rentId2RentInfo[rentId].renter;
        return renter;
    }

    function notify(NotifyType tp, string calldata machineId) external nonReentrant onlyDBCAIContract returns (bool) {
        if (tp == NotifyType.ContractRegister) {
            registered = true;
            return true;
        }

        bool isStaking = stakingContract.isStaking(machineId);
        if (!isStaking) {
            return false;
        }

        if (tp == NotifyType.MachineOffline) {
            uint256 rentId = machineId2RentId[machineId];
            RentInfo memory rentInfo = rentId2RentInfo[rentId];
            if (
                rentInfo.renter != address(0) && block.timestamp <= rentInfo.rentEndTime
                    && block.timestamp > rentInfo.rentStatTime
            ) {
                // 包月租赁离线：不惩罚、不终止，仅停止挖矿奖励
                if (machineId2IsMonthlyRent[machineId]) {
                    stakingContract.stopRewarding(machineId);
                    emit RemoveCalcPointOnOffline(machineId);
                    return true;
                }
                // 非包月：触发轻量 slash 流程（扣罚金+结束租赁，不解质押不下架）+ 按比例退费 + 清理状态
                SlashInfo memory slashInfo = newSlashInfo(
                    rentInfo.stakeHolder,
                    rentInfo.machineId,
                    SLASH_AMOUNT,
                    rentInfo.rentStatTime,
                    rentInfo.rentEndTime,
                    block.timestamp - rentInfo.rentStatTime,
                    SlashType.Offline,
                    rentInfo.renter
                );
                addSlashInfoAndReportLight(slashInfo);

                // 惩罚性退费：未用部分全退 + 已用部分最多24h也退给租户（矿工不拿）
                _terminateRentOnSlashWithPenalty(machineId, rentId, rentInfo);

                emit SlashMachineOnOffline(
                    rentInfo.stakeHolder,
                    rentInfo.machineId,
                    rentInfo.renter,
                    1000 ether,
                    rentInfo.rentStatTime,
                    rentInfo.rentEndTime,
                    SlashType.Offline
                );
            } else if (rentInfo.renter != address(0) && block.timestamp > rentInfo.rentEndTime) {
                // 租赁已过期但未清理，强制清理租赁状态并处理费用
                _cleanupExpiredRentOnOffline(machineId, rentId, rentInfo);
            } else {
                stakingContract.stopRewarding(machineId);
                emit RemoveCalcPointOnOffline(machineId);
            }
        } else if (tp == NotifyType.MachineOnline && stakingContract.isStakingButOffline(machineId)) {
            stakingContract.recoverRewarding(machineId);
            emit AddCalcPointOnline(machineId);
        }else if (tp == NotifyType.MachineUnregister) {
            stakingContract.updateMachineRegisterStatus(machineId,false);
        }else if (tp == NotifyType.MachineRegister) {
            stakingContract.updateMachineRegisterStatus(machineId,true);
        }
        return true;
    }
    function getSlashInfosByMachineId(string memory machineId, uint256 pageNumber, uint256 pageSize)
        external
        view
        returns (SlashInfo[] memory paginatedSlashInfos, uint256 totalCount)
    {
        totalCount = machineId2SlashInfos[machineId].length;

        if (pageNumber == 0 || pageSize == 0 || totalCount == 0) {
            return (new SlashInfo[](0), 0);
        }

        // Calculate the start index for the requested page
        uint256 startIndex = (pageNumber - 1) * pageSize;

        // Ensure startIndex is within bounds
        if (startIndex >= totalCount) {
            return (new SlashInfo[](0), totalCount);
        }

        // Calculate the end index for pagination
        uint256 endIndex = startIndex + pageSize > totalCount ? totalCount : startIndex + pageSize;
        uint256 resultSize = endIndex - startIndex;

        // Create a new array for paginated results
        paginatedSlashInfos = new SlashInfo[](resultSize);

        // Populate the paginated array
        for (uint256 i = 0; i < resultSize; i++) {
            paginatedSlashInfos[i] = machineId2SlashInfos[machineId][startIndex + i];
        }
    }

    function paidSlash(string memory machineId) external onlyStakingContract {
        SlashInfo[] storage slashInfos = machineId2SlashInfos[machineId];
        for (uint256 i = 0; i < slashInfos.length; i++) {
            if (slashInfos[i].paid) {
                continue;
            }
            slashInfos[i].paid = true;
            if (machineId2UnpaidSlashCount[machineId] > 0) {
                machineId2UnpaidSlashCount[machineId]--;
            }
            // 全部赔付后清零，表示机器恢复正常状态
            if (machineId2UnpaidSlashCount[machineId] == 0) {
                machineId2LastSlashTimestamp[machineId] = 0;
            }
            emit PaidSlash(machineId);
            return;
        }
    }

    function isInSlashing(string memory machineId) public view returns (bool) {
        return machineId2SlashInfo[machineId].renter != address(0) && machineId2SlashInfo[machineId].paid == false;
    }

    /// @notice 租赁进行中机器离线时，终止租赁并按比例退费给用户
    /// @dev Slash 流程调用此函数，按已用时间计算费用，剩余退还给租户
    function _terminateRentOnSlash(string memory machineId, uint256 rentId, RentInfo memory rentInfo) internal {
        FeeInfo memory feeInfo = rentId2FeeInfoInDLC[rentId];

        // 计算已用时间比例
        uint256 rentDuration = rentInfo.rentEndTime - rentInfo.rentStatTime;
        uint256 usedDuration = block.timestamp - rentInfo.rentStatTime;

        // 防止除零
        if (rentDuration == 0) {
            rentDuration = 1;
        }

        // 计算各费用的已用部分
        uint256 usedBaseFee = (feeInfo.baseFee * usedDuration) / rentDuration;
        uint256 usedPlatformFee = (feeInfo.platformFee * usedDuration) / rentDuration;

        // 获取付款人（代理租用或租户自己）
        address payer = machine2ProxyRented[machineId] ? machine2ProxyRentPayer[machineId] : rentInfo.renter;
        if (payer == address(0)) {
            payer = rentInfo.renter;
        }

        if (!feeInfo.isV1) {
            // V2 (或旧数据默认): extraFee 是 Point Token
            IERC20 pointToken = IERC20(address(0x9b09b4B7a748079DAd5c280dCf66428e48E38Cd6));
            uint256 pointTokenBalance = pointToken.balanceOf(address(this));
            uint256 availablePointToken = feeInfo.extraFee > pointTokenBalance ? pointTokenBalance : feeInfo.extraFee;
            uint256 usedExtraFee = (availablePointToken * usedDuration) / rentDuration;

            // 计算退还金额
            uint256 payBackDLCFee = (feeInfo.baseFee - usedBaseFee) + (feeInfo.platformFee - usedPlatformFee);
            uint256 payBackExtraFee = availablePointToken - usedExtraFee;

            // 退还 DLC 给付款人
            if (payBackDLCFee > 0) {
                SafeERC20.safeTransfer(feeToken, payer, payBackDLCFee);
                emit PayBackFee(machineId, rentId, payer, payBackDLCFee);
            }

            // 退还 Point Token 给付款人
            if (payBackExtraFee > 0) {
                SafeERC20.safeTransfer(pointToken, payer, payBackExtraFee);
                emit PayBackExtraFee(machineId, rentId, payer, payBackExtraFee);
            }

            // 销毁已用的 baseFee
            if (usedBaseFee > 0) {
                feeToken.approve(address(this), usedBaseFee);
                feeToken.burnFrom(address(this), usedBaseFee);
                emit BurnedFee(machineId, rentId, block.timestamp, usedBaseFee, rentInfo.renter, 1);
                totalBurnedAmount += usedBaseFee;
            }

            // 已用的 extraFee (Point Token) 转给机器持有者
            if (usedExtraFee > 0) {
                // [v12 PayoutWallet] DLP 续租已用部分发到矿工自定义 payout
                SafeERC20.safeTransfer(pointToken, _getPayoutFor(rentInfo.stakeHolder), usedExtraFee);
                emit ExtraRentFeeTransfer(rentInfo.stakeHolder, rentId, usedExtraFee);
            }
        } else {
            // V1 (isV1 = true): extraFee 是 DLC
            uint256 usedExtraFee = (feeInfo.extraFee * usedDuration) / rentDuration;
            uint256 payBackExtraFee = feeInfo.extraFee - usedExtraFee;

            // 计算退还金额 (DLC)
            uint256 payBackDLCFee = (feeInfo.baseFee - usedBaseFee) + (feeInfo.platformFee - usedPlatformFee) + payBackExtraFee;

            // 退还 DLC 给付款人
            if (payBackDLCFee > 0) {
                SafeERC20.safeTransfer(feeToken, payer, payBackDLCFee);
                emit PayBackFee(machineId, rentId, payer, payBackDLCFee);
            }

            // 销毁已用的 baseFee
            if (usedBaseFee > 0) {
                feeToken.approve(address(this), usedBaseFee);
                feeToken.burnFrom(address(this), usedBaseFee);
                emit BurnedFee(machineId, rentId, block.timestamp, usedBaseFee, rentInfo.renter, 1);
                totalBurnedAmount += usedBaseFee;
            }

            // 已用的 extraFee (DLC) 转给机器持有者
            if (usedExtraFee > 0) {
                // [v12 PayoutWallet] DLC 续租已用部分发到矿工自定义 payout (V1 legacy)
                SafeERC20.safeTransfer(feeToken, _getPayoutFor(rentInfo.stakeHolder), usedExtraFee);
                emit ExtraRentFeeTransfer(rentInfo.stakeHolder, rentId, usedExtraFee);
            }
        }

        // 已用的 platformFee 分配给平台
        if (usedPlatformFee > 0) {
            distributePlatformFee(rentId, machineId, usedPlatformFee);
        }

        // 清理 Rent 合约状态
        machineId2LastRentEndBlock[machineId] = block.number;
        machine2ProxyRented[machineId] = false;
        delete rentId2RentInfo[rentId];
        delete machineId2RentId[machineId];
        delete machineId2IsMonthlyRent[machineId];
        delete rentId2FeeInfoInDLC[rentId];

        emit EndRentMachine(rentInfo.stakeHolder, rentId, machineId, block.timestamp, rentInfo.renter);
    }

    /// @notice 惩罚性退费：未用部分全退 + 已用部分最多24h也退给租户（矿工不拿）
    /// @dev 与 _terminateRentOnSlash 区别：矿工已赚的 extraFee（最多24h）作为惩罚退给租户
    function _terminateRentOnSlashWithPenalty(string memory machineId, uint256 rentId, RentInfo memory rentInfo) internal {
        FeeInfo memory feeInfo = rentId2FeeInfoInDLC[rentId];

        uint256 rentDuration = rentInfo.rentEndTime - rentInfo.rentStatTime;
        uint256 usedDuration = block.timestamp - rentInfo.rentStatTime;
        if (rentDuration == 0) { rentDuration = 1; }

        // 惩罚上限：已使用部分最多 24 小时
        uint256 penaltyDuration = usedDuration > 24 hours ? 24 hours : usedDuration;

        uint256 usedBaseFee = (feeInfo.baseFee * usedDuration) / rentDuration;
        uint256 usedPlatformFee = (feeInfo.platformFee * usedDuration) / rentDuration;

        address payer = machine2ProxyRented[machineId] ? machine2ProxyRentPayer[machineId] : rentInfo.renter;
        if (payer == address(0)) { payer = rentInfo.renter; }

        if (!feeInfo.isV1) {
            // V2: extraFee 是 Point Token (DLP)
            IERC20 pointToken = IERC20(address(0x9b09b4B7a748079DAd5c280dCf66428e48E38Cd6));
            uint256 pointTokenBalance = pointToken.balanceOf(address(this));
            uint256 availablePointToken = feeInfo.extraFee > pointTokenBalance ? pointTokenBalance : feeInfo.extraFee;
            uint256 usedExtraFee = (availablePointToken * usedDuration) / rentDuration;

            // 惩罚部分：已用 extraFee 中最多 24h 的金额退给租户（不给矿工）
            uint256 penaltyExtraFee = (availablePointToken * penaltyDuration) / rentDuration;
            // 超出 24h 惩罚的部分正常给矿工
            uint256 minerExtraFee = usedExtraFee > penaltyExtraFee ? usedExtraFee - penaltyExtraFee : 0;

            // 退给租户：未使用部分 + 惩罚部分
            uint256 payBackExtraFee = (availablePointToken - usedExtraFee) + penaltyExtraFee;
            uint256 payBackDLCFee = (feeInfo.baseFee - usedBaseFee) + (feeInfo.platformFee - usedPlatformFee);

            if (payBackDLCFee > 0) {
                SafeERC20.safeTransfer(feeToken, payer, payBackDLCFee);
                emit PayBackFee(machineId, rentId, payer, payBackDLCFee);
            }
            if (payBackExtraFee > 0) {
                uint256 ptBal0 = pointToken.balanceOf(address(this));
                uint256 refundPt = payBackExtraFee > ptBal0 ? ptBal0 : payBackExtraFee;
                if (refundPt > 0) {
                    SafeERC20.safeTransfer(pointToken, payer, refundPt);
                    emit PayBackExtraFee(machineId, rentId, payer, refundPt);
                }
                // M-2: 记录余额不足导致的退款差额，供链下系统补偿
                if (refundPt < payBackExtraFee) {
                    emit PayBackExtraFeeShortfall(machineId, rentId, payer, payBackExtraFee, refundPt);
                }
            }

            // burn 和转账前检查余额，防止 revert 阻塞 notify
            {
                uint256 dlcBal = feeToken.balanceOf(address(this));
                uint256 burnAmt = usedBaseFee > dlcBal ? dlcBal : usedBaseFee;
                if (burnAmt > 0) {
                    feeToken.approve(address(this), burnAmt);
                    feeToken.burnFrom(address(this), burnAmt);
                    emit BurnedFee(machineId, rentId, block.timestamp, burnAmt, rentInfo.renter, 1);
                    totalBurnedAmount += burnAmt;
                }
            }

            // 矿工只拿超过 24h 惩罚的部分
            if (minerExtraFee > 0) {
                uint256 ptBal = pointToken.balanceOf(address(this));
                uint256 transferAmt = minerExtraFee > ptBal ? ptBal : minerExtraFee;
                if (transferAmt > 0) {
                    // [v12 PayoutWallet] DLP slash 后矿工剩余部分发到自定义 payout
                    SafeERC20.safeTransfer(pointToken, _getPayoutFor(rentInfo.stakeHolder), transferAmt);
                    emit ExtraRentFeeTransfer(rentInfo.stakeHolder, rentId, transferAmt);
                }
            }
        } else {
            // V1: extraFee 是 DLC — 加余额保护防止 revert 导致整个 notify 阻塞
            uint256 dlcBalance = feeToken.balanceOf(address(this));
            uint256 availableDLC = feeInfo.extraFee > dlcBalance ? dlcBalance : feeInfo.extraFee;
            uint256 usedExtraFee = (availableDLC * usedDuration) / rentDuration;
            uint256 penaltyExtraFee = (availableDLC * penaltyDuration) / rentDuration;
            uint256 minerExtraFee = usedExtraFee > penaltyExtraFee ? usedExtraFee - penaltyExtraFee : 0;

            // 退给租户：未使用 + 惩罚（全 DLC）
            uint256 payBackDLCFee = (feeInfo.baseFee - usedBaseFee) + (feeInfo.platformFee - usedPlatformFee)
                + (availableDLC - usedExtraFee) + penaltyExtraFee;

            // 防止超出实际余额
            uint256 actualBalance = feeToken.balanceOf(address(this));
            if (payBackDLCFee > actualBalance) { payBackDLCFee = actualBalance; }

            if (payBackDLCFee > 0) {
                SafeERC20.safeTransfer(feeToken, payer, payBackDLCFee);
                emit PayBackFee(machineId, rentId, payer, payBackDLCFee);
            }

            {
                uint256 dlcBal2 = feeToken.balanceOf(address(this));
                uint256 burnAmt2 = usedBaseFee > dlcBal2 ? dlcBal2 : usedBaseFee;
                if (burnAmt2 > 0) {
                    feeToken.approve(address(this), burnAmt2);
                    feeToken.burnFrom(address(this), burnAmt2);
                    emit BurnedFee(machineId, rentId, block.timestamp, burnAmt2, rentInfo.renter, 1);
                    totalBurnedAmount += burnAmt2;
                }
            }

            if (minerExtraFee > 0) {
                uint256 dlcBal3 = feeToken.balanceOf(address(this));
                uint256 transferAmt3 = minerExtraFee > dlcBal3 ? dlcBal3 : minerExtraFee;
                if (transferAmt3 > 0) {
                    // [v12 PayoutWallet] DLC slash 后矿工剩余部分发到自定义 payout (V1 legacy)
                    SafeERC20.safeTransfer(feeToken, _getPayoutFor(rentInfo.stakeHolder), transferAmt3);
                    emit ExtraRentFeeTransfer(rentInfo.stakeHolder, rentId, transferAmt3);
                }
            }
        }

        {
            uint256 dlcBal4 = feeToken.balanceOf(address(this));
            uint256 platAmt = usedPlatformFee > dlcBal4 ? dlcBal4 : usedPlatformFee;
            if (platAmt > 0) {
                distributePlatformFee(rentId, machineId, platAmt);
            }
        }

        machineId2LastRentEndBlock[machineId] = block.number;
        machine2ProxyRented[machineId] = false;
        delete rentId2RentInfo[rentId];
        delete machineId2RentId[machineId];
        delete machineId2IsMonthlyRent[machineId];
        delete rentId2FeeInfoInDLC[rentId];

        emit EndRentMachine(rentInfo.stakeHolder, rentId, machineId, block.timestamp, rentInfo.renter);
    }

    /// @notice 当机器离线且租赁已过期时，清理租赁状态并处理费用
    /// @dev 租赁已过期（用户已使用完），费用正常分配给机器持有者
    function _cleanupExpiredRentOnOffline(string memory machineId, uint256 rentId, RentInfo memory rentInfo) internal {
        FeeInfo memory feeInfo = rentId2FeeInfoInDLC[rentId];

        // 销毁 baseFee
        if (feeInfo.baseFee > 0) {
            feeToken.approve(address(this), feeInfo.baseFee);
            feeToken.burnFrom(address(this), feeInfo.baseFee);
            emit BurnedFee(machineId, rentId, block.timestamp, feeInfo.baseFee, rentInfo.renter, 1);
            totalBurnedAmount += feeInfo.baseFee;
        }

        // extraFee 转给机器持有者（租赁已完成，不退还）
        if (feeInfo.extraFee > 0) {
            if (!feeInfo.isV1) {
                // V2 (或旧数据默认): extraFee 是 Point Token
                IERC20 pointToken = IERC20(address(0x9b09b4B7a748079DAd5c280dCf66428e48E38Cd6));
                uint256 pointTokenBalance = pointToken.balanceOf(address(this));
                uint256 availablePointToken = feeInfo.extraFee > pointTokenBalance ? pointTokenBalance : feeInfo.extraFee;
                if (availablePointToken > 0) {
                    // [v12 PayoutWallet] DLP 全额结算发到矿工自定义 payout
                    SafeERC20.safeTransfer(pointToken, _getPayoutFor(rentInfo.stakeHolder), availablePointToken);
                    emit ExtraRentFeeTransfer(rentInfo.stakeHolder, rentId, availablePointToken);
                }
            } else {
                // V1: extraFee 是 DLC
                // [v12 PayoutWallet] DLC 全额结算发到矿工自定义 payout (V1 legacy)
                SafeERC20.safeTransfer(feeToken, _getPayoutFor(rentInfo.stakeHolder), feeInfo.extraFee);
                emit ExtraRentFeeTransfer(rentInfo.stakeHolder, rentId, feeInfo.extraFee);
            }
        }

        // platformFee 分配给平台
        if (feeInfo.platformFee > 0) {
            distributePlatformFee(rentId, machineId, feeInfo.platformFee);
        }

        // 通知 Staking 合约清理状态
        stakingContract.endRentMachineWhenMachineOfflineAfterRentEnd(machineId);

        // 清理 Rent 合约状态
        machineId2LastRentEndBlock[machineId] = block.number;
        machine2ProxyRented[machineId] = false;
        delete rentId2RentInfo[rentId];
        delete machineId2RentId[machineId];
        delete machineId2IsMonthlyRent[machineId];
        delete rentId2FeeInfoInDLC[rentId];

        emit EndRentMachine(rentInfo.stakeHolder, rentId, machineId, rentInfo.rentEndTime, rentInfo.renter);
    }

    /// @notice 强制清理不一致的租赁状态
    /// @dev 用于修复 Rent 合约有租赁记录但 Staking 合约 isRentedByUser 为 false 的情况
    /// @dev 只有租赁到期后才能调用
    function forceCleanupRentInfo(string calldata machineId) external onlyOwner {
        uint256 rentId = machineId2RentId[machineId];
        RentInfo memory rentInfo = rentId2RentInfo[rentId];
        require(rentInfo.renter != address(0), "no rent info to cleanup");
        require(block.timestamp >= rentInfo.rentEndTime, "rent not expired");

        machineId2LastRentEndBlock[machineId] = block.number;
        delete rentId2RentInfo[rentId];
        delete machineId2RentId[machineId];
        delete machineId2IsMonthlyRent[machineId];
        delete rentId2FeeInfoInDLC[rentId];
        machine2ProxyRented[machineId] = false;

        emit EndRentMachine(rentInfo.stakeHolder, rentId, machineId, rentInfo.rentEndTime, rentInfo.renter);
    }

    /// @notice 强制清理 v1 存储残留的租赁状态（跳过 rentEndTime 检查）
    /// @dev v1→v2 升级后 RentInfo 结构体字段错位，rentEndTime 为天文数字导致 forceCleanupRentInfo 无法调用
    function forceCleanupRentInfoByOwner(string calldata machineId) external onlyOwner {
        uint256 rentId = machineId2RentId[machineId];
        RentInfo memory rentInfo = rentId2RentInfo[rentId];
        require(rentInfo.renter != address(0) || rentId != 0, "no rent info to cleanup");

        machineId2LastRentEndBlock[machineId] = block.number;
        delete rentId2RentInfo[rentId];
        delete machineId2RentId[machineId];
        delete machineId2IsMonthlyRent[machineId];
        delete rentId2FeeInfoInDLC[rentId];
        machine2ProxyRented[machineId] = false;

        emit EndRentMachine(rentInfo.stakeHolder, rentId, machineId, rentInfo.rentEndTime, rentInfo.renter);
    }

    event ReverseUnpaidRenewal(
        string machineId,
        uint256 rentId,
        uint256 renewalIndex,
        uint256 secondsReversed,
        uint256 dlcRefunded,
        uint256 pointRefunded,
        address renter,
        address payer
    );

    /// @notice [v14] 撤销一笔"平台已垫付但用户未付款"的续租：按 _renewRentV2 记录的 escrow 台账(renewalIndex)
    ///   精确撤回该笔续租的秒数+各 fee，退回链上记录的垫付方(machine2ProxyRentPayer)。绝不删除/终止整个租约。
    ///   铁律：只撤这笔续租，不终止订单；require 撤销后 rentEndTime 仍 > now，绝不切用户已付费/在用时段。
    /// @dev 背景：approve 续租是"平台先 proxyRenewRentV2 把 DLC+DLP 垫付进本合约托管 → 之后再向用户 transferFrom
    ///   收款"。用户收款失败时，平台垫付的 fee 卡在合约里、随租约到期发给矿工/销毁 → 平台净亏（已确认 348 笔
    ///   ≈110万 DLP+3200万 DLC 历史敞口）。
    /// @dev 安全模型(经多专家审计重构)：
    ///   - 不接受 caller 自报金额：秒数与各 fee 一律取自 _renewRentV2 入账时记录的 RenewalSegment，秒与钱天然同步，
    ///     杜绝"secondsToReverse=1 却撤满额 fee"的解耦超额退款/DoS。
    ///   - seg.consumed 标记防重复撤销同一笔。
    ///   - 仅限平台垫付(machine2ProxyRented)的非月租 V2 租约；退款只发链上记录的 payer，不接受任意 refundTo。
    ///   - 退款封顶合约实际余额(min(balance))，防共享托管池被超额抽走殃及其他在租机器。
    ///   - 仅 owner(多签/冷钱包)可调，不再含 canUpgradeAddress(后端热钱包)，与资金敏感操作权限对齐。
    /// @param machineId 机器 ID
    /// @param renewalIndex rentId2RenewalSegments[rentId] 中要撤销的那笔续租下标
    function adminReverseUnpaidRenewal(string calldata machineId, uint256 renewalIndex) external nonReentrant {
        // [v15] owner(冷钱包) 或 clawbackAdmin(低权限运维钱包, KMS 签名) 可调。
        //   该函数本身不接受任意退款地址(只退 seg.payer=链上记录的平台垫付方)、不改关键参数、不能升级,
        //   故授予 clawbackAdmin 不扩大其能力面: 它只能触发"把未付款续租的垫付退回平台"这一确定动作。
        require(msg.sender == owner() || (clawbackAdmin != address(0) && msg.sender == clawbackAdmin), "not authorized");

        uint256 rentId = machineId2RentId[machineId];
        RentInfo storage rentInfo = rentId2RentInfo[rentId];
        require(rentInfo.renter != address(0), "no active rent");
        require(rentInfo.rentEndTime > block.timestamp, "rent ended");
        // 仅平台垫付(proxy-rented)的非月租租约可撤；普通用户直租一律拒绝(scope 限定)
        require(machine2ProxyRented[machineId], "not proxy-rented");
        require(!machineId2IsMonthlyRent[machineId], "monthly not allowed");

        FeeInfo storage feeInfo = rentId2FeeInfoInDLC[rentId];
        require(!feeInfo.isV1, "only V2 rental");

        RenewalSegment[] storage segs = rentId2RenewalSegments[rentId];
        require(renewalIndex < segs.length, "bad renewalIndex");
        RenewalSegment storage seg = segs[renewalIndex];
        require(!seg.consumed, "already reversed");
        // ★ 退款发回该笔续租的【真实付款方】(seg.payer), 而非租约级 machine2ProxyRentPayer。
        //   proxy 机器上租客可经 renewRentV2 自付续租, 此时 seg.payer=租客; 若硬退给平台会盗走租客的钱(二轮审计 CRITICAL)。
        address payer = seg.payer;
        require(payer != address(0), "seg payer zero");

        // 铁律：撤销后 rentEndTime 仍须 > now，绝不切用户已付费/在用时段
        require(rentInfo.rentEndTime - seg.rentSeconds > block.timestamp, "would cut used/active time");
        // feeInfo 必须仍持有该 segment 的量(若已被其它撤销/消费扣减到不足则拒，防下溢)
        require(
            feeInfo.baseFee >= seg.baseFee && feeInfo.platformFee >= seg.platformFee
                && feeInfo.extraFee >= seg.extraFee,
            "fee already consumed"
        );

        // effects(先改状态，CEI)
        seg.consumed = true;
        rentInfo.rentEndTime -= seg.rentSeconds;
        feeInfo.baseFee -= seg.baseFee;
        feeInfo.platformFee -= seg.platformFee;
        feeInfo.extraFee -= seg.extraFee;

        // interactions：退回 payer，封顶合约实际余额(共享池防御)
        uint256 dlcRefund = seg.baseFee + seg.platformFee;
        uint256 dlcBal = feeToken.balanceOf(address(this));
        if (dlcRefund > dlcBal) dlcRefund = dlcBal;
        if (dlcRefund > 0) {
            SafeERC20.safeTransfer(feeToken, payer, dlcRefund);
        }
        uint256 pointRefund = seg.extraFee;
        IERC20 pointToken = IERC20(address(0x9b09b4B7a748079DAd5c280dCf66428e48E38Cd6));
        uint256 pointBal = pointToken.balanceOf(address(this));
        if (pointRefund > pointBal) pointRefund = pointBal;
        if (pointRefund > 0) {
            SafeERC20.safeTransfer(pointToken, payer, pointRefund);
        }
        emit ReverseUnpaidRenewal(machineId, rentId, renewalIndex, seg.rentSeconds, dlcRefund, pointRefund, rentInfo.renter, payer);
    }

    function distributePlatformFee(uint256 rentId, string memory machineId, uint256 platformFee) internal {
        (address[] memory beneficiaries, uint256[] memory rates,) = stakingContract.getMachineConfig(machineId);
        for (uint8 i = 0; i < beneficiaries.length; i++) {
            uint256 amount = platformFee * rates[i] / 100;
            SafeERC20.safeTransfer(feeToken, beneficiaries[i], amount);
            emit PlatformFeeTransfer(beneficiaries[i], rentId, amount);
        }
    }
}
