// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import "./interface/IRewardToken.sol";
import "./interface/IRentContract.sol";
import "./interface/IDBCAIContract.sol";
import "./interface/ILongStakeContract.sol";

import "forge-std/console.sol";

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {RewardCalculatorLib} from "./library/RewardCalculatorLib.sol";
import {ToolLib} from "./library/ToolLib.sol";

import "@openzeppelin/contracts/utils/math/Math.sol";
import {NFTStakingState} from "./NFTStakingState.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @custom:oz-upgrades-from OldNFTStaking
contract NFTStaking is
    NFTStakingState,
    Initializable,
    ReentrancyGuardUpgradeable,
    OwnableUpgradeable,
    UUPSUpgradeable,
    IERC1155Receiver
{
    string public constant PROJECT_NAME = "DeepLinkEVM";
    uint8 public constant SECONDS_PER_BLOCK = 6;
    uint256 public constant BASE_RESERVE_AMOUNT = 10_000 ether;
    uint256 public constant REWARD_DURATION = 60 days;
    uint8 public constant MAX_NFTS_PER_MACHINE = 20;
    uint256 public constant LOCK_PERIOD = 180 days;

    // [NEW 2026-05-10] Phase 7+ auto-advance constants (whitepaper 7.4 第 6 项 Mining For GPU 16% halving every 4 years)
    // Mining Race (phase 1-6) 结束后 (rewardStartAtTimestamp + 420d), 自动进入 6 个减半周期, 每周期 4 年
    // 第 1 周期 (phase 7) = 8B / 4y = ~5.48M/day, 第 2 周期 (phase 8) = 4B / 4y = ~2.74M/day, ... 减半到 phase 12
    // 总和 ≈ 16B (几何级数 8+4+2+1+0.5+0.25 = 15.75B)
    uint256 public constant PHASE6_BOOST_DURATION = REWARD_DURATION * 7;  // 420 days
    uint256 public constant NORMAL_PHASE_DURATION = 4 * 365 days;  // 1460 days = 4 years
    uint256 public constant NUM_NORMAL_PHASES = 6;  // phase 7-12
    uint256 public constant PHASE7_FIRST_ALLOCATION = 8_000_000_000 ether;  // 8B for phase 7
    StakingType public constant STAKING_TYPE = StakingType.ShortTerm;

    IDBCAIContract public dbcAIContract;
    IERC1155 public nftToken;
    IRewardToken public rewardToken;
    address public longStakeContractAddress;

    address public canUpgradeAddress;
    uint256 public totalDistributedRewardAmount;
    uint256 public rewardStartGPUThreshold;
    uint256 public rewardStartAtTimestamp;

    uint256 public initRewardAmount;
    bool public depositedReward;

    uint256 public totalAdjustUnit;
    uint256 public dailyRewardAmount;

    uint256 public totalStakingGpuCount;
    RewardCalculatorLib.RewardsPerShare public rewardsPerCalcPoint;

    string[] public stakedMachineIds;

    enum StakingType {
        ShortTerm,
        LongTerm,
        Free
    }

    enum MachineStatus {
        Normal,
        Blocking
    }

    struct LockedRewardDetail {
        uint256 totalAmount;
        uint256 lockTime;
        uint256 unlockTime;
        uint256 claimedAmount;
    }

    struct ApprovedReportInfo {
        address renter;
    }

    struct StakeInfo {
        address holder;
        uint256 startAtTimestamp;
        uint256 lastClaimAtTimestamp;
        uint256 endAtTimestamp;
        uint256 calcPoint;
        uint256 reservedAmount;
        uint256[] nftTokenIds;
        uint256[] tokenIdBalances;
        uint256 nftCount;
        uint256 claimedAmount;
        bool isRentedByUser;
        uint256 gpuCount;
        uint256 nextRenterCanRentAt;
    }

    struct BeneficiaryInfo {
        address beneficiary;
        uint256 rate;
    }

    mapping(address => bool) public dlcClientWalletAddress;
    mapping(address => string[]) public holder2MachineIds;
    mapping(string => LockedRewardDetail[]) public machineId2LockedRewardDetails;
    mapping(string => ApprovedReportInfo[]) private pendingSlashedMachineId2Renter;
    mapping(string => StakeInfo) public machineId2StakeInfos;
    mapping(string => LockedRewardDetail) public machineId2LockedRewardDetail;
    mapping(string => bool) public machineId2Rented;
    mapping(string => RewardCalculatorLib.UserRewards) public machineId2StakeUnitRewards;
    mapping(string => bool) private statedMachinesMap;

    uint256 public constant rewardPerShareAtRewardStart = 770415857426136133;
    uint256 public constant SLASH_AMOUNT = 1_000 ether;
    uint256 public phase;

    mapping(string => bool) private machineId2Personal;
    mapping(string => uint256) public machineId2ExtraRentFeeInUSDPerMinutes;
    uint256 public maxExtraRentFeeInUSDPerMinutes;

    mapping(string => MachineStatus) public machineId2MachineStatus;

    BeneficiaryInfo[] public globalBeneficiaryInfos;
    mapping(string => BeneficiaryInfo[]) public machineId2BeneficiaryInfos;

    uint256 public platformFeeRate;

    event Staked(
        address indexed stakeholder, string machineId, uint256 originCalcPoint, uint256 calcPoint, uint256 stakeHours
    );

    event StakedGPUType(string machineId, string gpuType);
    event AddedStakeHours(address indexed stakeholder, string machineId, uint256 stakeHours);

    event ReserveDLC(string machineId, uint256 amount);
    event Unstaked(address indexed stakeholder, string machineId, uint256 paybackReserveAmount);
    event Claimed(
        address indexed stakeholder,
        string machineId,
        uint256 totalRewardAmount,
        uint256 moveToUserWalletAmount,
        uint256 moveToReservedAmount,
        bool paidSlash
    );

    event PaySlash(string machineId, address renter, uint256 slashAmount);
    event RentMachine(address indexed machineOwner, string machineId, uint256 rentFee);
    event EndRentMachineFee(address indexed machineOwner, string machineId, uint256 baseRentFee, uint256 extraRentFee);
    event EndRentMachine(address indexed machineOwner, string machineId, uint256 nextCanRentTime);
    event ReportMachineFault(string machineId, address renter);
    event ReportMachineFaultLight(string machineId, address renter, uint256 nextCanRentTime);
    event RewardsPerCalcPointUpdate(uint256 accumulatedPerShareBefore, uint256 accumulatedPerShareAfter);
    event MoveToReserveAmount(string machineId, address holder, uint256 amount);
    event RenewRent(string machineId, address holder, uint256 rentFee);
    event AfterAddHoursEndTime(string machineId, uint256 endTimestamp);
    event ExitStakingForOffline(string machineId, address holder);
    event ExitStakingForBlocking(string machineId, address holder);

    event RecoverRewarding(string machineId, address holder);
    event RecoverRewardingForBlocking(string machineId, address holder);
    event MachineUnregistered(string machineId);
    event MachineRegistered(string machineId);
    event MachinePersonalChanged(string indexed machineId, bool isPersonal);
    // error

    error CallerNotRentContract();
    error ZeroAddress();
    error AddressExists();
    error CanNotUpgrade(address);
    error TimestampLessThanCurrent();
    error MachineNotStaked(string machineId);
    error MachineIsStaking(string machineId);
    error StakeAmountLessThanReserve(string machineId, uint256 amount);
    error MemorySizeLessThan16G(uint256 mem);
    error GPUTypeNotMatch(string gpuType);
    error ZeroCalcPoint();
    error InvalidNFTLength(uint256 tokenIdLength, uint256 balanceLength);
    error NotMachineOwner(address);
    error ZeroNFTTokenIds();
    error NFTCountGreaterThan20();
    error NotPaidSlashBeforeClaim(string machineId, uint256 slashAmount);
    error NotStakeHolder(string machineId, address currentAddress);
    error MachineRentedByUser();
    error MachineNotRented();
    error NotAdmin();
    error MachineNotStakeEnoughDBC();
    error InvalidStakeHours();
    error RewardEnd();
    error MachineNotOnlineOrRegistered();
    error NotMachineOwnerOrAdmin();
    error MachineStillRegistered();
    error StakingInLongTerm();
    error IsStaking();
    error MachineHasUnpaidSlash(string machineId);
    error InRenting();
    error RewardNotEnough();
    error IsPersonalMachine();
    error MaxRentExtraFeeNotSet();
    error CanNotOverExtraFeeLimit(uint256 maxFee);
    error TotalRateNotEq100();
    error StakeNotEnd();

    // [v17 PayoutWallet]
    error ExpiredSignature();
    error InvalidNonce();
    error InvalidOwnerSignature();
    error InvalidAdminSignature();
    error PayoutAdminNotInitialized();
    error RedundantPayout();
    error PayoutAlreadyInitialized();
    error PayoutCannotBeContract();
    error StakerMustBeEOA();
    error DeadlineTooFar();  // Round-8 Agent B: 防长期钓鱼 sig

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function onERC1155BatchReceived(
        address, /* unusedParameter */
        address, /* unusedParameter */
        uint256[] calldata, /* unusedParameter */
        uint256[] calldata, /* unusedParameter */
        bytes calldata /* unusedParameter */
    ) external pure override returns (bytes4) {
        return this.onERC1155BatchReceived.selector;
    }

    function onERC1155Received(
        address, /* unusedParameter */
        address, /* unusedParameter */
        uint256, /* unusedParameter */
        uint256, /* unusedParameter */
        bytes calldata /* unusedParameter */
    ) external pure override returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC1155Receiver).interfaceId;
    }

    modifier onlyRentContract() {
        require(msg.sender == address(rentContract), CallerNotRentContract());
        _;
    }

    modifier onlyDLCClientWallet() {
        require(dlcClientWalletAddress[msg.sender] || msg.sender == owner(), NotAdmin());
        _;
    }

    modifier isValidConfigs(BeneficiaryInfo[] calldata globalBeneficiaryInfos_) {
        uint256 totalRate;
        for (uint256 i = 0; i < globalBeneficiaryInfos_.length; i++) {
            require(globalBeneficiaryInfos_[i].beneficiary != address(0), ZeroAddress());
            totalRate += globalBeneficiaryInfos_[i].rate;
        }
        require(totalRate == 100 || (totalRate == 0 && globalBeneficiaryInfos_.length == 1), TotalRateNotEq100());
        _;
    }

    modifier canStake(
        address stakeholder,
        string memory machineId,
        uint256 stakeHours,
        uint256[] memory nftTokenIds,
        uint256[] memory nftTokenIdBalances
    ) {
        require(dlcClientWalletAddress[msg.sender], NotAdmin());
        StakeInfo memory stakeInfo = machineId2StakeInfos[machineId];
        require(stakeInfo.nftTokenIds.length == 0, IsStaking());
        require(dbcAIContract.freeGpuAmount(machineId) >= 1, MachineNotStakeEnoughDBC());
        require(
            nftTokenIds.length == nftTokenIdBalances.length,
            InvalidNFTLength(nftTokenIds.length, nftTokenIdBalances.length)
        );

        require((stakeHours >= 2), InvalidStakeHours());
        require((stakeHours <= 4320), InvalidStakeHours());

        require(!rewardEnd(), RewardEnd());
        (bool isOnline, bool isRegistered) = dbcAIContract.getMachineState(machineId, PROJECT_NAME, STAKING_TYPE);
        require(isOnline && isRegistered, MachineNotOnlineOrRegistered());
        require(!isStaking(machineId), MachineIsStaking(machineId));
        require(nftTokenIds.length > 0, ZeroNFTTokenIds());
        if (longStakeContractAddress != address(0)) {
            require(!ILongStakeContract(longStakeContractAddress).isStaking(machineId), StakingInLongTerm());
        }
        // try-catch: 兼容旧版 Rent 合约（无 hasUnpaidSlash 函数时跳过检查）
        try rentContract.hasUnpaidSlash(machineId) returns (bool unpaid) {
            require(!unpaid, MachineHasUnpaidSlash(machineId));
        } catch {}
        _;
    }

    function initialize(
        address _initialOwner,
        address _nftToken,
        address _rewardToken,
        address _rentContract,
        address _dbcAIContract,
        uint8 phaseLevel
    ) public initializer {
        __ReentrancyGuard_init();
        __Ownable_init(_initialOwner);
        __UUPSUpgradeable_init();

        rewardToken = IRewardToken(_rewardToken);
        nftToken = IERC1155(_nftToken);
        rentContract = IRentContract(_rentContract);
        dbcAIContract = IDBCAIContract(_dbcAIContract);

        if (phaseLevel == 1) {
            rewardStartGPUThreshold = 500;
            initRewardAmount = 180_000_000 ether;
        }
        if (phaseLevel == 2) {
            rewardStartGPUThreshold = 1000;
            initRewardAmount = 240_000_000 ether;
        }
        if (phaseLevel == 3) {
            rewardStartGPUThreshold = 2_000;
            initRewardAmount = 580_000_000 ether;
        }

        dailyRewardAmount = initRewardAmount / 60;

        canUpgradeAddress = msg.sender;
        rewardsPerCalcPoint.lastUpdated = block.timestamp;
    }

    function getRewardDuration() public view returns (uint256) {
        if (phase <= 1) {
            return REWARD_DURATION;
        }
        if (phase == 2) {
            return REWARD_DURATION * 2;
        }
        if (phase == 3) {
            return REWARD_DURATION * 3;
        }
        if (phase == 4) {
            return REWARD_DURATION * 4;
        }
        if (phase == 5) {
            return REWARD_DURATION * 5;
        }
        if (phase == 6) {
            // [FIX 2026-05-10] phase 6 duration 从 420d 扩展到 420d + 6×1460d = 9180d (~25.1 年)
            // 包含 Mining Race (boost 420d) + 6 个真正挖矿减半周期 (24 年)
            // 配合 getDailyRewardAmount() 时间感知, lib rewardEndAt 不再 cap 在 5/21
            // 25.1 年后 (2050-05-21) rewardEnd()=true, 挖矿正式停产
            return PHASE6_BOOST_DURATION + NORMAL_PHASE_DURATION * NUM_NORMAL_PHASES;
        }
        return 0;
    }

    function setPhase(uint8 _phase) external onlyOwner {
        require(_phase >= 1 && _phase <= 6, "Invalid phase");
        // require(rewardEnd(), "Current phaseReward not end");

        // [FIX 2026-05-10] 切换 boost phase 前先结算 OLD phase 累积奖励, 防止新 dailyRewardAmount 错误应用于旧时段
        // _getUpdatedRewardPerCalcPoint 会用当前 phase/dailyRewardAmount/rewardStart 计算到 block.timestamp 的累积
        // (注: phase 6 → 7+ 的真正挖矿切换是自动的, 不需要 setPhase, 见 getDailyRewardAmount)
        if (rewardStartAtTimestamp > 0) {
            _updateRewardPerCalcPoint();
        }

        phase = _phase;

        // ── Boost phases (Mining Race 期, 配额来自 whitepaper 7.4 第 12 项 3% Mining Race) ──
        if (phase == 1) {
            initRewardAmount = 180_000_000 ether;
        }
        if (phase == 2) {
            initRewardAmount =  240_000_000 ether;
        }
        if (phase == 3 || phase == 4 || phase == 5 || phase == 6) {
            initRewardAmount =  580_000_000 ether;
        }

        dailyRewardAmount = initRewardAmount / 60;
    }

    function setThreshold(uint256 _threshold) public onlyOwner {
        rewardStartGPUThreshold = _threshold;
    }

    function _authorizeUpgrade(address newImplementation) internal view override {
        require(newImplementation != address(0), ZeroAddress());
        require(msg.sender == canUpgradeAddress, CanNotUpgrade(msg.sender));
    }

    function setUpgradeAddress(address addr) external onlyOwner {
        canUpgradeAddress = addr;
    }

    function setRewardToken(address token) external onlyOwner {
        rewardToken = IRewardToken(token);
    }

    function setRentContract(address _rentContract) external onlyOwner {
        rentContract = IRentContract(_rentContract);
    }

    function setNftToken(address token) external onlyOwner {
        nftToken = IERC1155(token);
    }

    function setLongStakeContract(address _longStakeContract) public onlyOwner {
        longStakeContractAddress = _longStakeContract;
    }

    function setRewardStartAt(uint256 timestamp) external onlyOwner {
        require(timestamp >= block.timestamp, TimestampLessThanCurrent());
        rewardStartAtTimestamp = timestamp;
    }

    function setDLCClientWallets(address[] calldata addrs) external onlyOwner {
        for (uint256 i = 0; i < addrs.length; i++) {
            require(addrs[i] != address(0), ZeroAddress());
            require(dlcClientWalletAddress[addrs[i]] == false, AddressExists());
            dlcClientWalletAddress[addrs[i]] = true;
        }
    }

    // v19 [2026-12-26]: 原来只能加不能删, 换下来的旧钱包(私钥已泄露)一直有这个权限:
    // 能改全局手续费和收款人、屏蔽机器、改机器额外价格。
    function removeDLCClientWallets(address[] calldata addrs) external onlyOwner {
        for (uint256 i = 0; i < addrs.length; i++) {
            delete dlcClientWalletAddress[addrs[i]];
            emit DLCClientWalletRemoved(addrs[i]);
        }
    }

    event DLCClientWalletRemoved(address indexed wallet);

    function validateMachineIds(string[] memory machineIds, bool isValid) external onlyDLCClientWallet {
        for (uint256 i = 0; i < machineIds.length; i++) {
            string memory machineId = machineIds[i];
            MachineStatus oldStatus = machineId2MachineStatus[machineId];
            if (isValid && oldStatus == MachineStatus.Blocking) {
                machineId2MachineStatus[machineId] = MachineStatus.Normal;
                _recoverRewarding(machineId,true);
            } else if (!isValid && oldStatus == MachineStatus.Normal) {
                machineId2MachineStatus[machineId] = MachineStatus.Blocking;
                _stopRewarding(machineId,true);
            }
        }
    }

    function setDBCAIContract(address addr) external onlyOwner {
        dbcAIContract = IDBCAIContract(addr);
    }

    function addDLCToStake(string memory machineId, uint256 amount) external onlyDLCClientWallet nonReentrant {
        require(isStaking(machineId), MachineNotStaked(machineId));
        if (amount == 0) {
            return;
        }
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        ApprovedReportInfo[] memory approvedReportInfos = pendingSlashedMachineId2Renter[machineId];

        if (approvedReportInfos.length > 0) {
            require(
                amount == BASE_RESERVE_AMOUNT * approvedReportInfos.length,
                StakeAmountLessThanReserve(machineId, amount)
            );
            for (uint8 i = 0; i < approvedReportInfos.length; i++) {
                // pay slash to renters
                payToRenterForSlashing(machineId, stakeInfo, approvedReportInfos[i].renter, false);
                amount -= BASE_RESERVE_AMOUNT;
            }
            delete pendingSlashedMachineId2Renter[machineId];
        }

        _joinStaking(machineId, stakeInfo.calcPoint, amount + stakeInfo.reservedAmount);
        //        NFTStakingState.addReserveAmount(machineId, stakeInfo.holder, amount);
        emit ReserveDLC(machineId, amount);
    }

    function revertIfMachineInfoCanNotStake(uint256 calcPoint, string memory gpuType, uint256 mem) internal pure {
        require(mem >= 16, MemorySizeLessThan16G(mem));
        require(ToolLib.checkString(gpuType), GPUTypeNotMatch(gpuType));
        require(calcPoint > 0, ZeroCalcPoint());
    }

    function _tryInitMachineLockRewardInfo(string memory machineId, uint256 currentTime) internal {
        if (machineId2LockedRewardDetail[machineId].lockTime == 0) {
            machineId2LockedRewardDetail[machineId] = LockedRewardDetail({
                totalAmount: 0,
                lockTime: currentTime,
                unlockTime: currentTime + LOCK_PERIOD,
                claimedAmount: 0
            });
        }
    }

    function stakeV2(
        address stakeholder,
        string calldata machineId,
        uint256[] calldata nftTokenIds,
        uint256[] calldata nftTokenIdBalances,
        uint256 stakeHours,
        bool _isPersonalMachine
    )
        external
        onlyDLCClientWallet
        canStake(stakeholder, machineId, stakeHours, nftTokenIds, nftTokenIdBalances)
        nonReentrant
    {
        (address machineOwner, uint256 calcPoint,, string memory gpuType,,,,, uint256 mem) =
            dbcAIContract.getMachineInfo(machineId, true);
        require(machineOwner == stakeholder, NotMachineOwner(machineOwner));
        revertIfMachineInfoCanNotStake(calcPoint, gpuType, mem);

        uint256 nftCount = getNFTCount(nftTokenIdBalances);
        require(nftCount <= MAX_NFTS_PER_MACHINE, NFTCountGreaterThan20());
        uint256 originCalcPoint = calcPoint;
        calcPoint = calcPoint * nftCount;
        uint256 currentTime = block.timestamp;
        uint256 stakeEndAt = 0;
        if (stakeHours > 0) {
            stakeEndAt = currentTime + stakeHours * 1 hours;
        }

        uint8 gpuCount = 1;
        if (!statedMachinesMap[machineId]) {
            statedMachinesMap[machineId] = true;
            totalGpuCount += gpuCount;
        }

        machineId2Personal[machineId] = _isPersonalMachine;

        totalStakingGpuCount += gpuCount;
        if (totalGpuCount >= rewardStartGPUThreshold && rewardStartAtTimestamp == 0) {
            rewardStartAtTimestamp = currentTime;
        }

        nftToken.safeBatchTransferFrom(stakeholder, address(this), nftTokenIds, nftTokenIdBalances, "transfer");
        machineId2StakeInfos[machineId] = StakeInfo({
            startAtTimestamp: currentTime,
            lastClaimAtTimestamp: currentTime,
            endAtTimestamp: stakeEndAt,
            calcPoint: 0,
            reservedAmount: 0,
            nftTokenIds: nftTokenIds,
            tokenIdBalances: nftTokenIdBalances,
            nftCount: nftCount,
            holder: stakeholder,
            claimedAmount: 0,
            isRentedByUser: false,
            gpuCount: gpuCount,
            nextRenterCanRentAt: currentTime
        });

        _joinStaking(machineId, calcPoint, 0);
        _tryInitMachineLockRewardInfo(machineId, currentTime);

        holder2MachineIds[stakeholder].push(machineId);
        dbcAIContract.reportStakingStatus(PROJECT_NAME, StakingType.ShortTerm, machineId, 1, true);
        emit Staked(stakeholder, machineId, originCalcPoint, calcPoint, stakeHours);
        emit StakedGPUType(machineId, gpuType);
    }

    function stake(
        address stakeholder,
        string calldata machineId,
        uint256[] calldata nftTokenIds,
        uint256[] calldata nftTokenIdBalances,
        uint256 stakeHours
    )
        external
        onlyDLCClientWallet
        canStake(stakeholder, machineId, stakeHours, nftTokenIds, nftTokenIdBalances)
        nonReentrant
    {
        (address machineOwner, uint256 calcPoint,, string memory gpuType,,,,, uint256 mem) =
            dbcAIContract.getMachineInfo(machineId, true);
        require(machineOwner == stakeholder, NotMachineOwner(machineOwner));
        revertIfMachineInfoCanNotStake(calcPoint, gpuType, mem);

        uint256 nftCount = getNFTCount(nftTokenIdBalances);
        require(nftCount <= MAX_NFTS_PER_MACHINE, NFTCountGreaterThan20());
        uint256 originCalcPoint = calcPoint;
        calcPoint = calcPoint * nftCount;
        uint256 currentTime = block.timestamp;
        uint256 stakeEndAt = 0;
        if (stakeHours > 0) {
            stakeEndAt = currentTime + stakeHours * 1 hours;
        }

        uint8 gpuCount = 1;
        if (!statedMachinesMap[machineId]) {
            statedMachinesMap[machineId] = true;
            totalGpuCount += gpuCount;
        }

        totalStakingGpuCount += gpuCount;
        if (totalGpuCount >= rewardStartGPUThreshold && rewardStartAtTimestamp == 0) {
            rewardStartAtTimestamp = currentTime;
        }

        nftToken.safeBatchTransferFrom(stakeholder, address(this), nftTokenIds, nftTokenIdBalances, "transfer");
        machineId2StakeInfos[machineId] = StakeInfo({
            startAtTimestamp: currentTime,
            lastClaimAtTimestamp: currentTime,
            endAtTimestamp: stakeEndAt,
            calcPoint: 0,
            reservedAmount: 0,
            nftTokenIds: nftTokenIds,
            tokenIdBalances: nftTokenIdBalances,
            nftCount: nftCount,
            holder: stakeholder,
            claimedAmount: 0,
            isRentedByUser: rentContract.isRented(machineId),
            gpuCount: gpuCount,
            nextRenterCanRentAt: currentTime
        });

        _joinStaking(machineId, calcPoint, 0);
        _tryInitMachineLockRewardInfo(machineId, currentTime);

        holder2MachineIds[stakeholder].push(machineId);
        dbcAIContract.reportStakingStatus(PROJECT_NAME, StakingType.ShortTerm, machineId, 1, true);
        emit Staked(stakeholder, machineId, originCalcPoint, calcPoint, stakeHours);
        emit StakedGPUType(machineId, gpuType);
    }

    function addStakeHours(string memory machineId, uint256 additionHours) external {
        require(additionHours >= 2, InvalidStakeHours());
        require(additionHours <= 4320, InvalidStakeHours());
        uint256 additionSeconds = additionHours * 1 hours;

        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        require(stakeInfo.holder == msg.sender, NotStakeHolder(machineId, msg.sender));
        require(block.timestamp < stakeInfo.endAtTimestamp, MachineNotStaked(machineId));

        stakeInfo.endAtTimestamp += additionSeconds;

        // 修复：endRentMachine 在质押即将到期时将 nextRenterCanRentAt 设为 0（禁止新租赁），
        // 增加时长后质押已续期，需将 nextRenterCanRentAt 恢复为可租状态
        if (stakeInfo.nextRenterCanRentAt == 0 && !stakeInfo.isRentedByUser) {
            stakeInfo.nextRenterCanRentAt = block.timestamp;
        }

        emit AddedStakeHours(msg.sender, machineId, additionHours);
        emit AfterAddHoursEndTime(machineId, stakeInfo.endAtTimestamp);
    }

    function machineIsBlocked(string memory machineId) external view returns (bool) {
        MachineStatus status = machineId2MachineStatus[machineId];
        return status == MachineStatus.Blocking;
    }

    function setMaxExtraRentFeeInUSDPerMinutes(uint256 feeInUSD) external onlyOwner {
        maxExtraRentFeeInUSDPerMinutes = feeInUSD;
    }

    function getMachineExtraRentFee(string memory machineId) external view returns (uint256) {
        return machineId2ExtraRentFeeInUSDPerMinutes[machineId];
    }

    function setExtraRentFeeInUSDPerMinutes(string calldata machineId, uint256 feeInUSD) external {
        require(!machineId2Personal[machineId], IsPersonalMachine());
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        require(msg.sender == stakeInfo.holder, NotMachineOwner(msg.sender));
        require(maxExtraRentFeeInUSDPerMinutes > 0, MaxRentExtraFeeNotSet());
        require(feeInUSD <= maxExtraRentFeeInUSDPerMinutes, CanNotOverExtraFeeLimit(maxExtraRentFeeInUSDPerMinutes));

        machineId2ExtraRentFeeInUSDPerMinutes[machineId] = feeInUSD;
    }

    /// @notice Admin 批量设置网吧机器额外价格（矿工未设置或超上限时由管理员统一设置）
    event ExtraRentFeeSetByAdmin(string machineId, uint256 feeInUSD);
    function setExtraRentFeeByAdmin(string[] calldata machineIds, uint256 feeInUSD) external {
        // [v17] payoutAdmin (官方 payout 签名钱包) 也可代矿工批量设价
        require(msg.sender == owner() || dlcClientWalletAddress[msg.sender] || (payoutAdmin != address(0) && msg.sender == payoutAdmin), NotAdmin());
        require(machineIds.length <= 100, "batch too large");
        require(maxExtraRentFeeInUSDPerMinutes > 0, MaxRentExtraFeeNotSet());
        require(feeInUSD <= maxExtraRentFeeInUSDPerMinutes, CanNotOverExtraFeeLimit(maxExtraRentFeeInUSDPerMinutes));
        for (uint256 i = 0; i < machineIds.length; i++) {
            machineId2ExtraRentFeeInUSDPerMinutes[machineIds[i]] = feeInUSD;
            emit ExtraRentFeeSetByAdmin(machineIds[i], feeInUSD);
        }
    }

    function getPendingSlashCount(string memory machineId) public view returns (uint256) {
        return pendingSlashedMachineId2Renter[machineId].length;
    }

    function getRewardInfo(string memory machineId)
        public
        view
        returns (uint256 newRewardAmount, uint256 canClaimAmount, uint256 lockedAmount, uint256 claimedAmount)
    {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];

        uint256 totalRewardAmount = calculateRewards(machineId);
        (uint256 _canClaimAmount, uint256 _lockedAmount) = _getRewardDetail(totalRewardAmount);
        (uint256 releaseAmount, uint256 lockedAmountBefore) = calculateReleaseReward(machineId);

        return (
            totalRewardAmount,
            _canClaimAmount + releaseAmount,
            _lockedAmount + lockedAmountBefore,
            stakeInfo.claimedAmount
        );
    }

    function getNFTCount(uint256[] memory nftTokenIdBalances) internal pure returns (uint256 nftCount) {
        for (uint256 i = 0; i < nftTokenIdBalances.length; i++) {
            nftCount += nftTokenIdBalances[i];
        }

        return nftCount;
    }

    function _claim(string memory machineId) internal {
        if (!rewardStart()) {
            return;
        }

        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        uint256 machineShares = _getMachineShares(stakeInfo.calcPoint, stakeInfo.reservedAmount);
        _updateMachineRewards(machineId, machineShares);

        address stakeholder = stakeInfo.holder;
        uint256 currentTimestamp = block.timestamp;

        bool _isStaking = isStaking(machineId);
        uint256 rewardAmount = calculateRewards(machineId);

        machineId2StakeUnitRewards[machineId].accumulated = 0;

        (uint256 canClaimAmount, uint256 lockedAmount) = _getRewardDetail(rewardAmount);

        (uint256 _dailyReleaseAmount,) = calculateReleaseRewardAndUpdate(machineId);
        canClaimAmount += _dailyReleaseAmount;

        ApprovedReportInfo[] storage approvedReportInfos = pendingSlashedMachineId2Renter[machineId];
        bool slashed = approvedReportInfos.length > 0;
        uint256 moveToReserveAmount = 0;
        if (canClaimAmount > 0 && (_isStaking || slashed)) {
            if (stakeInfo.reservedAmount < BASE_RESERVE_AMOUNT) {
                (uint256 _moveToReserveAmount, uint256 leftAmountCanClaim) =
                    tryMoveReserve(machineId, canClaimAmount, stakeInfo);
                canClaimAmount = leftAmountCanClaim;
                moveToReserveAmount = _moveToReserveAmount;
            }
        }

        bool paidSlash = false;
        if (slashed && stakeInfo.reservedAmount >= SLASH_AMOUNT) {
            ApprovedReportInfo memory lastSlashInfo = approvedReportInfos[approvedReportInfos.length - 1];
            payToRenterForSlashing(machineId, stakeInfo, lastSlashInfo.renter, true);
            approvedReportInfos.pop();
            paidSlash = true;
            //            NFTStakingState.subReserveAmount(msg.sender, machineId, BASE_RESERVE_AMOUNT);
        }

        if (stakeInfo.reservedAmount < BASE_RESERVE_AMOUNT && _isStaking) {
            (uint256 _moveToReserveAmount, uint256 leftAmountCanClaim) =
                tryMoveReserve(machineId, canClaimAmount, stakeInfo);
            canClaimAmount = leftAmountCanClaim;
            // [v17 fix] Round-6 Agent B P4: 必须累加而非覆盖, 否则 claimedAmount + totalDistributedRewardAmount 少计第一次 move 的 X
            moveToReserveAmount += _moveToReserveAmount;
        }

        if (canClaimAmount > 0) {
            require(rewardToken.balanceOf(address(this)) - totalReservedAmount >= canClaimAmount, RewardNotEnough());
            // [v17 PayoutWallet] DLC 奖励发到矿工自定义 payout (默认还是 stakeholder)
            SafeERC20.safeTransfer(rewardToken, _getPayoutFor(stakeholder), canClaimAmount);
        }

        uint256 totalRewardAmount = canClaimAmount + moveToReserveAmount;
        totalDistributedRewardAmount += totalRewardAmount;
        stakeInfo.claimedAmount += totalRewardAmount;
        stakeInfo.lastClaimAtTimestamp = currentTimestamp;
        //        NFTStakingState.addClaimedRewardAmount(
        //            msg.sender, machineId, rewardAmount + _dailyReleaseAmount, totalRewardAmount
        //        );

        if (lockedAmount > 0) {
            machineId2LockedRewardDetail[machineId].totalAmount += lockedAmount;
        }

        emit Claimed(
            stakeholder, machineId, rewardAmount + _dailyReleaseAmount, canClaimAmount, moveToReserveAmount, paidSlash
        );
    }

    function getMachineIdsByStakeholder(address holder) external view returns (string[] memory) {
        return holder2MachineIds[holder];
    }

    function getAllRewardInfo(address holder)
        external
        view
        returns (uint256 availableRewardAmount, uint256 canClaimAmount, uint256 lockedAmount, uint256 claimedAmount)
    {
        string[] memory machineIds = holder2MachineIds[holder];
        for (uint256 i = 0; i < machineIds.length; i++) {
            (uint256 _availableRewardAmount, uint256 _canClaimAmount, uint256 _lockedAmount, uint256 _claimedAmount) =
                getRewardInfo(machineIds[i]);
            availableRewardAmount += _availableRewardAmount;
            canClaimAmount += _canClaimAmount;
            lockedAmount += _lockedAmount;
            claimedAmount += _claimedAmount;
        }
        return (availableRewardAmount, canClaimAmount, lockedAmount, claimedAmount);
    }

    function endTime() external view returns (uint256) {
        return rewardStartAtTimestamp + getRewardDuration();
    }

    /// @dev [v17 Round-7 Agent A] 加 nonReentrant 深度防御
    ///      DLC 标准 ERC20 无 ERC777 hook + payout 限 EOA, 实际无 reentry 风险
    ///      加 modifier 防御未来 EIP-7702 (Pectra) EOA delegate 场景
    function claim(string memory machineId) public nonReentrant {
        address stakeholder = msg.sender;
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];

        require(stakeInfo.holder == stakeholder, NotStakeHolder(machineId, stakeholder));

        _claim(machineId);
    }

    function tryMoveReserve(string memory machineId, uint256 canClaimAmount, StakeInfo storage stakeInfo)
        internal
        returns (uint256 moveToReserveAmount, uint256 leftAmountCanClaim)
    {
        uint256 leftAmountShouldReserve = BASE_RESERVE_AMOUNT - stakeInfo.reservedAmount;
        if (canClaimAmount >= leftAmountShouldReserve) {
            canClaimAmount -= leftAmountShouldReserve;
            moveToReserveAmount = leftAmountShouldReserve;
        } else {
            moveToReserveAmount = canClaimAmount;
            canClaimAmount = 0;
        }

        // the amount should be transfer to reserve
        totalReservedAmount += moveToReserveAmount;
        stakeInfo.reservedAmount += moveToReserveAmount;
        //        NFTStakingState.addReserveAmount(machineId, stakeInfo.holder, moveToReserveAmount);
        if (moveToReserveAmount > 0) {
            emit MoveToReserveAmount(machineId, stakeInfo.holder, moveToReserveAmount);
        }
        return (moveToReserveAmount, canClaimAmount);
    }

    function renewRentMachine(string memory machineId, uint256 rentFee) external onlyRentAddress {
        StakeInfo memory stakeInfo = machineId2StakeInfos[machineId];
        emit RenewRent(machineId, stakeInfo.holder, rentFee);
    }

    function calculateReleaseRewardAndUpdate(string memory machineId)
        internal
        returns (uint256 releaseAmount, uint256 lockedAmount)
    {
        LockedRewardDetail storage lockedRewardDetail = machineId2LockedRewardDetail[machineId];
        if (lockedRewardDetail.totalAmount > 0 && lockedRewardDetail.totalAmount == lockedRewardDetail.claimedAmount) {
            return (0, 0);
        }

        if (block.timestamp > lockedRewardDetail.unlockTime) {
            releaseAmount = lockedRewardDetail.totalAmount - lockedRewardDetail.claimedAmount;
            lockedRewardDetail.claimedAmount = lockedRewardDetail.totalAmount;
            return (releaseAmount, 0);
        }

        uint256 totalUnlocked =
            (block.timestamp - lockedRewardDetail.lockTime) * lockedRewardDetail.totalAmount / LOCK_PERIOD;
        releaseAmount = totalUnlocked - lockedRewardDetail.claimedAmount;
        lockedRewardDetail.claimedAmount += releaseAmount;
        return (releaseAmount, lockedRewardDetail.totalAmount - releaseAmount);
    }

    function calculateReleaseReward(string memory machineId)
        public
        view
        returns (uint256 releaseAmount, uint256 lockedAmount)
    {
        LockedRewardDetail storage lockedRewardDetail = machineId2LockedRewardDetail[machineId];
        if (lockedRewardDetail.totalAmount > 0 && lockedRewardDetail.totalAmount == lockedRewardDetail.claimedAmount) {
            return (0, 0);
        }

        if (block.timestamp > lockedRewardDetail.unlockTime) {
            releaseAmount = lockedRewardDetail.totalAmount - lockedRewardDetail.claimedAmount;
            return (releaseAmount, 0);
        }

        uint256 totalUnlocked =
            (block.timestamp - lockedRewardDetail.lockTime) * lockedRewardDetail.totalAmount / LOCK_PERIOD;
        releaseAmount = totalUnlocked - lockedRewardDetail.claimedAmount;
        return (releaseAmount, lockedRewardDetail.totalAmount - releaseAmount);
    }

    function unStake(string calldata machineId) public nonReentrant {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        if (msg.sender != address(rentContract)) {
            require(stakeInfo.startAtTimestamp > 0, MachineNotStaked(machineId));
            require(block.timestamp >= stakeInfo.endAtTimestamp, StakeNotEnd());
            require(!stakeInfo.isRentedByUser, MachineRentedByUser());
            // isRegistered check removed: staking expiry (StakeNotEnd) is sufficient protection.
            // _unStake() calls reportStakingStatus(false) to unregister automatically.
            // Previous check caused NFT lock-up when Detection Node didn't unregister expired machines.
        } else {
            emit ExitStakingForOffline(machineId, stakeInfo.holder);
        }
        _claim(machineId);
        _unStake(machineId, stakeInfo.holder);
    }

    function forceUnStake(string calldata machineId) external onlyOwner {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        _claim(machineId);
        _unStake(machineId, stakeInfo.holder);
    }

    /// @notice 强制清理质押记录（跳过 _claim，用于 slash 后 calcPoint=0 导致 _claim 溢出的情况）
    function forceCleanupStakeInfo(string calldata machineId) external onlyOwner {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        require(stakeInfo.holder != address(0), "no stake info");
        address stakeholder = stakeInfo.holder;

        // 归还 NFT（如果合约中还持有）
        if (stakeInfo.nftTokenIds.length > 0) {
            try nftToken.safeBatchTransferFrom(
                address(this), stakeholder, stakeInfo.nftTokenIds, stakeInfo.tokenIdBalances, "transfer"
            ) {} catch {}
        }

        // 归还 reservedAmount
        uint256 reservedAmount = stakeInfo.reservedAmount;
        if (reservedAmount > 0) {
            stakeInfo.reservedAmount = 0;
            totalReservedAmount = totalReservedAmount > reservedAmount ? totalReservedAmount - reservedAmount : 0;
            try rewardToken.transfer(stakeholder, reservedAmount) {} catch {}
        }

        // 清理 totalCalcPoint / totalAdjustUnit
        if (stakeInfo.calcPoint > 0) {
            uint256 oldLnReserved = ToolLib.LnUint256(
                reservedAmount > BASE_RESERVE_AMOUNT ? reservedAmount : BASE_RESERVE_AMOUNT
            );
            uint256 shares = stakeInfo.calcPoint * oldLnReserved;
            totalAdjustUnit = totalAdjustUnit > shares ? totalAdjustUnit - shares : 0;
            totalCalcPoint = totalCalcPoint > stakeInfo.calcPoint ? totalCalcPoint - stakeInfo.calcPoint : 0;
        }

        // 清理 holder 列表
        removeStakingMachineFromHolder(stakeholder, machineId);
        if (totalStakingGpuCount > 0) {
            totalStakingGpuCount -= 1;
        }

        // 清理 stakeInfo
        delete machineId2StakeInfos[machineId];

        // 通知链上注册表
        try dbcAIContract.reportStakingStatus(PROJECT_NAME, StakingType.ShortTerm, machineId, 1, false) {} catch {}

        emit Unstaked(stakeholder, machineId, reservedAmount);
    }

    /// @notice 强制从 dbcAI 注销机器（forceUnStake 后 try-catch 吞掉 revert 时用）
    function forceUnregisterDbcAI(string calldata machineId) external onlyOwner {
        dbcAIContract.reportStakingStatus(PROJECT_NAME, StakingType.ShortTerm, machineId, 1, false);
    }

    function unStakeByHolder(string calldata machineId) public nonReentrant {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        require(msg.sender == stakeInfo.holder, NotStakeHolder(machineId, msg.sender));
        require(stakeInfo.startAtTimestamp > 0, MachineNotStaked(machineId));
        require(stakeInfo.isRentedByUser == false, MachineRentedByUser());
        (, bool isRegistered) = dbcAIContract.getMachineState(machineId, PROJECT_NAME, STAKING_TYPE);
        require(!isRegistered, MachineStillRegistered());

        //        require(machineId2Rented[machineId] == false, InRenting());
        _claim(machineId);
        _unStake(machineId, stakeInfo.holder);
    }

    function _unStake(string calldata machineId, address stakeholder) internal {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        uint256 reservedAmount = stakeInfo.reservedAmount;

        if (reservedAmount > 0) {
            SafeERC20.safeTransfer(rewardToken, stakeholder, reservedAmount);
            stakeInfo.reservedAmount = 0;
            totalReservedAmount = totalReservedAmount > reservedAmount ? totalReservedAmount - reservedAmount : 0;
        }

        stakeInfo.endAtTimestamp = block.timestamp;
        nftToken.safeBatchTransferFrom(
            address(this), stakeholder, stakeInfo.nftTokenIds, stakeInfo.tokenIdBalances, "transfer"
        );
        stakeInfo.nftTokenIds = new uint256[](0);
        stakeInfo.tokenIdBalances = new uint256[](0);
        stakeInfo.nftCount = 0;
        _joinStaking(machineId, 0, 0);
        removeStakingMachineFromHolder(stakeholder, machineId);
        if (totalStakingGpuCount > 0) {
            totalStakingGpuCount -= 1;
        }

        //        NFTStakingState.removeMachine(stakeInfo.holder, machineId);
        // try-catch 防止跨合约重入导致 revert（dbcAI → Rent.notify → reportMachineFault → _unStake → dbcAI）
        try dbcAIContract.reportStakingStatus(PROJECT_NAME, StakingType.ShortTerm, machineId, 1, false) {} catch {}
        emit Unstaked(stakeholder, machineId, reservedAmount);
    }

    function removeStakingMachineFromHolder(address holder, string memory machineId) internal {
        string[] storage machineIds = holder2MachineIds[holder];
        for (uint256 i = 0; i < machineIds.length; i++) {
            if (keccak256(abi.encodePacked(machineIds[i])) == keccak256(abi.encodePacked(machineId))) {
                machineIds[i] = machineIds[machineIds.length - 1];
                machineIds.pop();
                break;
            }
        }
    }

    function getStakeHolder(string calldata machineId) external view returns (address) {
        StakeInfo memory stakeInfo = machineId2StakeInfos[machineId];
        return stakeInfo.holder;
    }

    function isStaking(string memory machineId) public view returns (bool) {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        bool _isStaking = stakeInfo.holder != address(0) && stakeInfo.startAtTimestamp > 0;
        if (stakeInfo.endAtTimestamp != 0) {
            _isStaking = _isStaking && block.timestamp < stakeInfo.endAtTimestamp;
        }
        return _isStaking;
    }

    function getLeftGPUCountToStartReward() public view returns (uint256) {
        return rewardStartGPUThreshold > totalGpuCount ? rewardStartGPUThreshold - totalGpuCount : 0;
    }

    function rentMachine(string calldata machineId) external onlyRentContract {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        stakeInfo.isRentedByUser = true;

        (, uint256 calcPoint,,,,,,,) = dbcAIContract.getMachineInfo(machineId, true);

        calcPoint = calcPoint * getNFTCount(stakeInfo.tokenIdBalances);
        uint256 newCalcPoint = (calcPoint * 13) / 10;
        _joinStaking(machineId, newCalcPoint, stakeInfo.reservedAmount);
        if (!machineId2Rented[machineId]) {
            machineId2Rented[machineId] = true;
        }
        // rentFee move to RentMachineFee event, so set 0 in current RentMachine event
        emit RentMachine(stakeInfo.holder, machineId, 0);
    }

    function endRentMachine(string calldata machineId, uint256 baseRentFee, uint256 extraRentFee)
        external
        onlyRentContract
    {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        require(stakeInfo.isRentedByUser, MachineNotRented());
        machineId2Rented[machineId] = false;
        if (stakeInfo.nftCount > 0) {
            stakeInfo.isRentedByUser = false;

            // 30 blocks
            stakeInfo.nextRenterCanRentAt = 300 + block.timestamp;
            if (block.timestamp > stakeInfo.endAtTimestamp - 1 hours) {
                stakeInfo.nextRenterCanRentAt = 0;
            }

            (, uint256 calcPoint,,,,,,,) = dbcAIContract.getMachineInfo(machineId, true);
            calcPoint = calcPoint * getNFTCount(stakeInfo.tokenIdBalances);
            _joinStaking(machineId, calcPoint, stakeInfo.reservedAmount);
        }

        delete machineId2BeneficiaryInfos[machineId];
        emit EndRentMachine(stakeInfo.holder, machineId, stakeInfo.nextRenterCanRentAt);
        emit EndRentMachineFee(stakeInfo.holder, machineId, baseRentFee, extraRentFee);
    }

    /// @notice 当机器离线且租赁已过期时，清理租赁状态
    /// @dev 用于处理租赁过期但未调用 endRentMachine 导致的状态不一致
    function endRentMachineWhenMachineOfflineAfterRentEnd(string calldata machineId) external onlyRentContract {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        machineId2Rented[machineId] = false;
        if (stakeInfo.isRentedByUser) {
            stakeInfo.isRentedByUser = false;
        }
        // 停止奖励（机器已离线）
        _stopRewarding(machineId, false);
        delete machineId2BeneficiaryInfos[machineId];
        emit EndRentMachine(stakeInfo.holder, machineId, 0);
    }

    function reportMachineFault(string calldata machineId, address renter) public onlyRentContract {
        if (!rewardStart()) {
            return;
        }

        if (renter == address(0)) {
            // if renter is not set, it means the machine is not rented by user
            // so we don't need to slash
            return;
        }
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        emit ReportMachineFault(machineId, renter);
        tryPaySlashOnReport(stakeInfo, machineId, renter);

        // 清理租赁状态（Rent 合约会同时清理自己的状态）
        machineId2Rented[machineId] = false;
        stakeInfo.isRentedByUser = false;
        delete machineId2BeneficiaryInfos[machineId];

        _claim(machineId);
        _unStake(machineId, stakeInfo.holder);
    }

    /// @notice 轻量惩罚：扣DLC罚金 + 结束租赁，但不解除NFT/DLC质押，不下架机器
    /// @dev 惩罚后机器保留在质押状态和白名单中，上线后自动可租
    ///      与 reportMachineFault 的区别：不调用 _unStake()，机器继续参与挖矿
    function reportMachineFaultLight(string calldata machineId, address renter) public onlyRentContract nonReentrant {
        if (!rewardStart()) {
            return;
        }

        if (renter == address(0)) {
            return;
        }

        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];

        // H-1: 验证机器确实已质押，未质押的机器不处理
        if (stakeInfo.holder == address(0)) {
            return;
        }

        // 1. 清理租赁状态（状态变更在外部调用之前，防止重入）
        machineId2Rented[machineId] = false;
        stakeInfo.isRentedByUser = false;
        delete machineId2BeneficiaryInfos[machineId];

        // 2. 先扣DLC罚金（M-1: slash 在 claim 之前，防止矿工先拿奖励再被扣不足）
        tryPaySlashOnReport(stakeInfo, machineId, renter);

        // 3. claim 未领奖励（slash 后再领，确保罚金优先）
        _claim(machineId);

        // 4. 设置冷却期（与 endRentMachine 一致，300秒）
        // C-1: 防止 endAtTimestamp < 1 hours 时下溢回滚
        stakeInfo.nextRenterCanRentAt = 300 + block.timestamp;
        if (stakeInfo.endAtTimestamp > 1 hours && block.timestamp > stakeInfo.endAtTimestamp - 1 hours) {
            stakeInfo.nextRenterCanRentAt = 0;
        }

        // 5. 恢复挖矿算力（不解除质押，机器继续参与挖矿）
        // C-2: try/catch 防止 dbcAI 合约异常阻塞整个惩罚链
        if (stakeInfo.nftCount > 0) {
            try dbcAIContract.getMachineInfo(machineId, true) returns (
                address, uint256 calcPoint, uint256, string memory, uint256, string memory, uint256, string memory, uint256
            ) {
                calcPoint = calcPoint * getNFTCount(stakeInfo.tokenIdBalances);
                _joinStaking(machineId, calcPoint, stakeInfo.reservedAmount);
            } catch {
                // dbcAI 合约异常（暂停/机器注销），跳过恢复算力
                // 机器不参与挖矿直到下次正常 _joinStaking
            }
        }

        emit ReportMachineFaultLight(machineId, renter, stakeInfo.nextRenterCanRentAt);
    }

    function tryPaySlashOnReport(StakeInfo storage stakeInfo, string memory machineId, address renter) internal {
        if (stakeInfo.reservedAmount >= SLASH_AMOUNT) {
            payToRenterForSlashing(machineId, stakeInfo, renter, true);
        } else {
            pendingSlashedMachineId2Renter[machineId].push(ApprovedReportInfo({renter: renter}));
        }
    }

    /// @notice 强制清理租赁状态（当 Rent 合约无记录但 isRentedByUser 仍为 true 时使用）
    /// @dev 任何人可调用，但需要 Rent 合约确认该机器无租赁记录
    ///      对齐 endRentMachine 的完整清理逻辑：重置 nextRenterCanRentAt + 恢复挖矿算力
    function forceCleanupRentStatus(string calldata machineId) external {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        require(stakeInfo.isRentedByUser == true, "not rented");
        require(!rentContract.isRented(machineId), "still rented in Rent contract");

        stakeInfo.isRentedByUser = false;
        machineId2Rented[machineId] = false;

        // 设置 5 分钟冷却期（与 endRentMachine 一致）
        stakeInfo.nextRenterCanRentAt = 300 + block.timestamp;
        if (block.timestamp > stakeInfo.endAtTimestamp - 1 hours) {
            stakeInfo.nextRenterCanRentAt = 0;
        }

        // 恢复挖矿算力（与 endRentMachine 一致）
        if (stakeInfo.nftCount > 0) {
            (, uint256 calcPoint,,,,,,,) = dbcAIContract.getMachineInfo(machineId, true);
            calcPoint = calcPoint * getNFTCount(stakeInfo.tokenIdBalances);
            _joinStaking(machineId, calcPoint, stakeInfo.reservedAmount);
        }

        delete machineId2BeneficiaryInfos[machineId];
        emit EndRentMachine(stakeInfo.holder, machineId, stakeInfo.nextRenterCanRentAt);
    }

    /// @notice 管理员修复 nextRenterCanRentAt（处理异常值 0 或过大导致 canRent=false）
    function fixNextRenterCanRentAt(string calldata machineId, uint256 value) external onlyOwner {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        require(stakeInfo.holder != address(0), "no stake info");
        stakeInfo.nextRenterCanRentAt = value;
    }

    function isStakingButOffline(string calldata machineId) external view returns (bool) {
        StakeInfo memory stakeInfo = machineId2StakeInfos[machineId];
        return stakeInfo.calcPoint == 0 && stakeInfo.nftCount > 0;
    }

    function getaCalcPoint(string memory machineId) external view returns (uint256) {
        StakeInfo memory info = machineId2StakeInfos[machineId];
        return info.calcPoint;
    }

    function getMachineInfo(string memory machineId)
        external
        view
        returns (
            address holder,
            uint256 calcPoint,
            uint256 startAtTimestamp,
            uint256 endAtTimestamp,
            uint256 nextRenterCanRentAt,
            uint256 reservedAmount,
            bool isOnline,
            bool isRegistered
        )
    {
        StakeInfo memory info = machineId2StakeInfos[machineId];
        (bool _isOnline, bool _isRegistered) = dbcAIContract.getMachineState(machineId, PROJECT_NAME, STAKING_TYPE);
        return (
            info.holder,
            info.calcPoint,
            info.startAtTimestamp,
            info.endAtTimestamp,
            info.nextRenterCanRentAt,
            info.reservedAmount,
            _isOnline,
            _isRegistered
        );
    }

    function payToRenterForSlashing(
        string memory machineId,
        StakeInfo storage stakeInfo,
        address renter,
        bool alreadyStaked
    ) internal {
        SafeERC20.safeTransfer(rewardToken, renter, SLASH_AMOUNT);
        if (alreadyStaked) {
            _joinStaking(machineId, stakeInfo.calcPoint, stakeInfo.reservedAmount - SLASH_AMOUNT);
        }

        rentContract.paidSlash(machineId);
        emit PaySlash(machineId, renter, SLASH_AMOUNT);
    }

    function getGlobalState() external view returns (uint256, uint256, uint256) {
        return (totalCalcPoint, totalReservedAmount, rewardStartAtTimestamp + getRewardDuration());
    }

    function _getRewardDetail(uint256 totalRewardAmount)
        internal
        pure
        returns (uint256 canClaimAmount, uint256 lockedAmount)
    {
        uint256 releaseImmediateAmount = totalRewardAmount / 10;
        uint256 releaseLinearLockedAmount = totalRewardAmount - releaseImmediateAmount;
        return (releaseImmediateAmount, releaseLinearLockedAmount);
    }

    function getReward(string memory machineId) external view returns (uint256) {
        return calculateRewards(machineId);
    }

    // [NEW 2026-05-10] 时间感知日产奖励 — Mining Race (phase 1-6 boost) 结束后自动进入减半周期
    // 不依赖 setPhase 手动调, 完全链上自动. 跨 phase 边界的小计算误差 (lib 用单一 rate 算 elapsed)
    // 在频繁 stake/claim 触发 _updateRewardPerCalcPoint 时被压到极小, 业务可接受.
    function getDailyRewardAmount() public view returns (uint256) {
        if (rewardStartAtTimestamp == 0) {
            return 0;
        }

        uint256 phase6End = rewardStartAtTimestamp + PHASE6_BOOST_DURATION;  // 2026-05-21
        if (block.timestamp < phase6End) {
            // 仍在 Mining Race boost 期 (phase 1-6), 用 setPhase 配置的 stored value
            return dailyRewardAmount;
        }

        // 自动 Normal mining phase: cycleIdx 0=phase7, 1=phase8, ..., 5=phase12
        uint256 cycleIdx = (block.timestamp - phase6End) / NORMAL_PHASE_DURATION;
        if (cycleIdx >= NUM_NORMAL_PHASES) {
            return 0;  // 24 年减半周期全部跑完, 挖矿停产
        }

        // 减半: phase 7 = 8B, phase 8 = 4B, phase 9 = 2B, phase 10 = 1B, phase 11 = 500M, phase 12 = 250M
        uint256 phaseAllocation = PHASE7_FIRST_ALLOCATION >> cycleIdx;
        return phaseAllocation / 1460;  // 4 年 = 1460 天
    }

    function rewardStart() internal view returns (bool) {
        return rewardStartAtTimestamp > 0 && block.timestamp >= rewardStartAtTimestamp;
    }

    function _updateRewardPerCalcPoint() internal {
        uint256 accumulatedPerShareBefore = rewardsPerCalcPoint.accumulatedPerShare;
        rewardsPerCalcPoint = _getUpdatedRewardPerCalcPoint();
        emit RewardsPerCalcPointUpdate(accumulatedPerShareBefore, rewardsPerCalcPoint.accumulatedPerShare);
    }

    function _getUpdatedRewardPerCalcPoint() internal view returns (RewardCalculatorLib.RewardsPerShare memory) {
        uint256 rewardsPerSeconds = (getDailyRewardAmount()) / 1 days;
        if (rewardStartAtTimestamp == 0) {
            return RewardCalculatorLib.RewardsPerShare(0, 0);
        }
        uint256 rewardEndAt = rewardStartAtTimestamp + getRewardDuration();

        RewardCalculatorLib.RewardsPerShare memory rewardsPerTokenUpdated = RewardCalculatorLib.getUpdateRewardsPerShare(
            rewardsPerCalcPoint, totalAdjustUnit, rewardsPerSeconds, rewardStartAtTimestamp, rewardEndAt
        );
        return rewardsPerTokenUpdated;
    }

    function _updateMachineRewards(string memory machineId, uint256 machineShares) internal {
        _updateRewardPerCalcPoint();

        RewardCalculatorLib.UserRewards memory machineRewards = machineId2StakeUnitRewards[machineId];
        if (machineRewards.lastAccumulatedPerShare == 0) {
            machineRewards.lastAccumulatedPerShare = rewardsPerCalcPoint.accumulatedPerShare;
        }
        RewardCalculatorLib.UserRewards memory machineRewardsUpdated =
            RewardCalculatorLib.getUpdateUserRewards(machineRewards, machineShares, rewardsPerCalcPoint);
        machineId2StakeUnitRewards[machineId] = machineRewardsUpdated;
    }

    function _getMachineShares(uint256 calcPoint, uint256 reservedAmount) public pure returns (uint256) {
        return
            calcPoint * ToolLib.LnUint256(reservedAmount > BASE_RESERVE_AMOUNT ? reservedAmount : BASE_RESERVE_AMOUNT);
    }



    function _stopRewarding(string memory machineId, bool isBlocking) internal {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        _joinStaking(machineId, 0, stakeInfo.reservedAmount);
        //        stakeInfo.calcPoint = 0;
        if (isBlocking) {
            emit ExitStakingForBlocking(machineId, stakeInfo.holder);
        }else{
            emit ExitStakingForOffline(machineId, stakeInfo.holder);
        }
    }

    function stopRewarding(string memory machineId) external onlyRentAddress {
        _stopRewarding(machineId, false);
    }

    function _recoverRewarding(string memory machineId, bool isBlocking) internal {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        if (stakeInfo.calcPoint != 0) {
            return;
        }

        (, uint256 calcPoint,,,,,,,) = dbcAIContract.getMachineInfo(machineId, true);
        calcPoint = calcPoint * stakeInfo.nftCount;
        _joinStaking(machineId, calcPoint, stakeInfo.reservedAmount);
        if (isBlocking) {
            emit RecoverRewardingForBlocking(machineId, stakeInfo.holder);
        }else{
            emit RecoverRewarding(machineId, stakeInfo.holder);
        }
    }

    function recoverRewarding(string memory machineId) public onlyRentAddress {
        _recoverRewarding(machineId,false);
    }

    function _joinStaking(string memory machineId, uint256 calcPoint, uint256 reserveAmount) internal {
        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];

        uint256 oldLnReserved = ToolLib.LnUint256(
            stakeInfo.reservedAmount > BASE_RESERVE_AMOUNT ? stakeInfo.reservedAmount : BASE_RESERVE_AMOUNT
        );

        uint256 machineShares = stakeInfo.calcPoint * oldLnReserved;

        uint256 newLnReserved =
            ToolLib.LnUint256(reserveAmount > BASE_RESERVE_AMOUNT ? reserveAmount : BASE_RESERVE_AMOUNT);

        // Safe subtraction to prevent underflow (can happen after forceCleanupStakeInfo adjusts globals)
        uint256 oldShares = stakeInfo.calcPoint * oldLnReserved;
        totalAdjustUnit = totalAdjustUnit > oldShares ? totalAdjustUnit - oldShares : 0;
        totalAdjustUnit += calcPoint * newLnReserved;

        // update machine rewards
        _updateMachineRewards(machineId, machineShares);

        totalCalcPoint = totalCalcPoint > stakeInfo.calcPoint
            ? totalCalcPoint - stakeInfo.calcPoint + calcPoint
            : calcPoint;

        stakeInfo.calcPoint = calcPoint;
        if (reserveAmount > stakeInfo.reservedAmount) {
            SafeERC20.safeTransferFrom(
                rewardToken, stakeInfo.holder, address(this), reserveAmount - stakeInfo.reservedAmount
            );
        }
        if (reserveAmount != stakeInfo.reservedAmount) {
            if (reserveAmount >= stakeInfo.reservedAmount) {
                totalReservedAmount = totalReservedAmount + reserveAmount - stakeInfo.reservedAmount;
            } else {
                uint256 diff = stakeInfo.reservedAmount - reserveAmount;
                totalReservedAmount = totalReservedAmount > diff ? totalReservedAmount - diff : 0;
            }
            stakeInfo.reservedAmount = reserveAmount;
        }
    }

    function calculateRewards(string memory machineId) public view returns (uint256) {
        StakeInfo memory stakeInfo = machineId2StakeInfos[machineId];
        if (stakeInfo.lastClaimAtTimestamp > stakeInfo.endAtTimestamp && stakeInfo.endAtTimestamp > 0) {
            return 0;
        }
        uint256 machineShares = _getMachineShares(stakeInfo.calcPoint, stakeInfo.reservedAmount);

        RewardCalculatorLib.UserRewards memory machineRewards = machineId2StakeUnitRewards[machineId];

        RewardCalculatorLib.RewardsPerShare memory currentRewardPerCalcPoint = _getUpdatedRewardPerCalcPoint();
        uint256 v = machineRewards.lastAccumulatedPerShare;
        if (machineRewards.lastAccumulatedPerShare == 0) {
            if (stakeInfo.startAtTimestamp < rewardStartAtTimestamp && stakeInfo.claimedAmount == 0) {
                v = rewardPerShareAtRewardStart;
            } else {
                v = rewardsPerCalcPoint.accumulatedPerShare;
            }
        }
        uint256 rewardAmount = RewardCalculatorLib.calculatePendingUserRewards(
            machineShares, v, currentRewardPerCalcPoint.accumulatedPerShare
        );

        return machineRewards.accumulated + rewardAmount;
    }

    function rewardEnd() public view returns (bool) {
        if (rewardStartAtTimestamp == 0) {
            return false;
        }
        return (block.timestamp > rewardStartAtTimestamp + getRewardDuration());
    }

    function getRewardEndAtTimestamp(uint256 stakeEndAtTimestamp) internal view returns (uint256) {
        uint256 rewardEndAt = rewardStartAtTimestamp + getRewardDuration();
        uint256 currentTime = block.timestamp;
        if (stakeEndAtTimestamp > rewardEndAt) {
            return rewardEndAt;
        } else if (stakeEndAtTimestamp > currentTime && stakeEndAtTimestamp - currentTime <= 1 hours) {
            return stakeEndAtTimestamp > 1 hours ? stakeEndAtTimestamp - 1 hours : 0;
        }
        if (stakeEndAtTimestamp != 0 && stakeEndAtTimestamp < currentTime) {
            return stakeEndAtTimestamp;
        }
        return currentTime;
    }

    function getRewardStartTime(uint256 _rewardStartAtTimestamp) public view returns (uint256) {
        if (_rewardStartAtTimestamp == 0) {
            return 0;
        }
        if (block.timestamp > _rewardStartAtTimestamp) {
            uint256 timeDuration = block.timestamp - _rewardStartAtTimestamp;
            return block.timestamp - timeDuration;
        }

        return block.timestamp + (_rewardStartAtTimestamp - block.timestamp);
    }

    //    function claimDLC() external onlyOwner {
    //        rewardToken.transfer(owner(), 3_960_000 ether);
    //    }

    function version() external pure returns (uint256) {
        return 19;
    }

    // ============================================================
    // [v17 PayoutWallet] 矿工独立收款钱包 (EIP-712 双签设置)
    // 决策: payoutAdmin 单点立即生效 / NFTStaking 单 source-of-truth / slash 发 staker / EIP-712 typed data
    // ============================================================

    // Storage (append-only)
    mapping(address => address) public stakerPayoutWallet;   // staker => payout (0 = 用 staker 自己)
    mapping(address => uint256) public payoutNonce;           // staker => nonce (防重放)
    address public payoutAdmin;                               // 官方签名钱包

    bytes32 public constant SET_PAYOUT_TYPEHASH = keccak256(
        "SetPayoutWallet(address staker,address newPayout,address payoutAdmin,uint256 nonce,uint256 deadline)"
    );

    bytes32 private _CACHED_DOMAIN_SEPARATOR;
    uint256 private _CACHED_CHAIN_ID;

    // [v18] stakeAdmin — 运维钱包, 可代矿工延长质押 (adminAddStakeHours, 跳过 holder 检查)
    // 从 __gap_payout 消耗 1 slot (45→44), 整块仍 50 slot, 存储布局 append-safe
    address public stakeAdmin;

    // Storage gap (50 slot 整块预留, 当前用 6 slot: mapping×2 + payoutAdmin + domain_cache + chainid_cache + stakeAdmin)
    uint256[44] private __gap_payout;

    event PayoutWalletChanged(
        address indexed staker,
        address oldPayout,
        address indexed newPayout,  // Round-8 Agent B P1: 后端按收款钱包反查 staker 列表
        uint256 nonce,
        uint256 timestamp
    );
    event PayoutAdminChanged(address indexed oldAdmin, address indexed newAdmin);
    /// @dev 区分 initializePayout (首次) vs setPayoutAdmin (轮换) — 后端审计更清晰
    event PayoutAdminInitialized(address indexed admin);
    event EIP712DomainInitialized(bytes32 domainSeparator);

    function _buildDomainSeparator() private view returns (bytes32) {
        return keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("DeepLinkPayout"),
            keccak256("1"),
            block.chainid,
            address(this)
        ));
    }

    function _domainSeparator() internal view returns (bytes32) {
        if (block.chainid == _CACHED_CHAIN_ID) {
            return _CACHED_DOMAIN_SEPARATOR;
        }
        return _buildDomainSeparator();
    }

    /// @notice 升级后 owner 单独调用一次以初始化 payoutAdmin
    /// @dev 必须用 owner 钱包调 (不能跟 upgradeToAndCall 原子化, 因为 canUpgradeAddress ≠ owner)
    function initializePayout(address admin) external onlyOwner {
        if (payoutAdmin != address(0)) revert PayoutAlreadyInitialized();
        // Round-8 Agent B P1: 错误处理风格统一 (custom error 替代 require)
        if (admin == address(0)) revert ZeroAddress();
        payoutAdmin = admin;
        _CACHED_CHAIN_ID = block.chainid;
        _CACHED_DOMAIN_SEPARATOR = _buildDomainSeparator();
        emit PayoutAdminInitialized(admin);  // 区分首次 init vs rotation
        emit PayoutAdminChanged(address(0), admin);  // 兼容下游订阅
        emit EIP712DomainInitialized(_CACHED_DOMAIN_SEPARATOR);
    }

    /// @notice 旋转官方签名钱包 — 旋转后所有 in-flight 双签 (含旧 admin) 自动失效
    function setPayoutAdmin(address newAdmin) external onlyOwner {
        if (newAdmin == address(0)) revert ZeroAddress();  // Round-8 Agent B P1: style 统一
        address old = payoutAdmin;
        payoutAdmin = newAdmin;
        emit PayoutAdminChanged(old, newAdmin);
    }

    /// @notice 双签设置矿工 payout 钱包
    /// @dev EIP-712 typed data, MetaMask 显示人类可读字段
    function setPayoutWallet(
        address staker,
        address newPayout,
        uint256 nonce,
        uint256 deadline,
        bytes calldata ownerSig,
        bytes calldata adminSig
    ) external {
        if (staker == address(0) || newPayout == staker) revert RedundantPayout();
        if (payoutAdmin == address(0)) revert PayoutAdminNotInitialized();
        if (block.timestamp > deadline) revert ExpiredSignature();
        // Round-8 Agent B P0: deadline 上限 7 天, 防长期钓鱼 sig
        // 攻击场景: 钓鱼网站后端构造 deadline=2050 的 typed data, 矿工误签 → admin 失守后任意时刻可改 payout
        if (deadline > block.timestamp + 7 days) revert DeadlineTooFar();
        if (nonce != payoutNonce[staker]) revert InvalidNonce();

        // [Round-4 Agent2] 显式拒绝合约钱包矿工 (Safe/Argent/Gnosis)
        // ECDSA.recover 不支持 EIP-1271, 合约 staker 永远验签失败. 显式 revert 给清晰错误
        // 99% 网吧矿工是 EOA, 排除合约 staker 不影响主流场景
        if (staker.code.length > 0) revert StakerMustBeEOA();

        // 拒绝合约地址作为 payout (防自卡 safeTransfer revert)
        // newPayout=0 (清除) 例外: code.length == 0 ✓
        if (newPayout != address(0) && newPayout.code.length > 0) revert PayoutCannotBeContract();

        bytes32 structHash = keccak256(abi.encode(
            SET_PAYOUT_TYPEHASH,
            staker,
            newPayout,
            payoutAdmin,
            nonce,
            deadline
        ));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), structHash));

        address recoveredOwner = ECDSA.recover(digest, ownerSig);
        if (recoveredOwner != staker) revert InvalidOwnerSignature();

        address recoveredAdmin = ECDSA.recover(digest, adminSig);
        if (recoveredAdmin != payoutAdmin) revert InvalidAdminSignature();

        address oldPayout = stakerPayoutWallet[staker];
        stakerPayoutWallet[staker] = newPayout;
        payoutNonce[staker] = nonce + 1;

        emit PayoutWalletChanged(staker, oldPayout, newPayout, nonce, block.timestamp);
    }

    /// @notice Rent 合约通过此函数查询矿工 payout (source of truth)
    function getPayoutFor(address staker) external view returns (address) {
        return _getPayoutFor(staker);
    }

    function _getPayoutFor(address staker) internal view returns (address) {
        address p = stakerPayoutWallet[staker];
        return p == address(0) ? staker : p;
    }

    // ============================================================
    // [v18 StakeAdmin] 管理员代矿工延长质押 (运维自动续期)
    // 决策: 仅"延长"不可缩短 / 跳过 holder 检查但保留"未到期才能延"+ bounds / emit 事件可审计
    // 用途: 每日脚本扫描剩余 <7 天的质押, 用 stakeAdmin 钱包自动延 3 月, 不碰矿工私钥
    // ============================================================

    event StakeAdminChanged(address indexed oldAdmin, address indexed newAdmin);
    event AdminAddedStakeHours(address indexed admin, string machineId, uint256 additionHours);

    /// @notice 设置/旋转 stakeAdmin 运维钱包 (onlyOwner)
    /// @dev 允许 newAdmin == address(0): 即"停用"运维角色, 之后只有 owner 能调 adminAddStakeHours.
    ///      (与 setPayoutAdmin 不同 — 后者 0 是"未初始化"sentinel 故禁止; 此处 0 是合法的停用开关)
    function setStakeAdmin(address newAdmin) external onlyOwner {
        address old = stakeAdmin;
        stakeAdmin = newAdmin;
        emit StakeAdminChanged(old, newAdmin);
    }

    /// @dev owner 或 stakeAdmin 鉴权 (stakeAdmin 未设时只有 owner 可用)
    function _onlyStakeAdmin() private view {
        require(msg.sender == owner() || (stakeAdmin != address(0) && msg.sender == stakeAdmin), NotAdmin());
    }

    /// @notice 管理员代延长单台机器质押时长 (跳过 holder 检查)
    /// @dev 保留与 addStakeHours 相同的 bounds [2,4320]h + "未到期才能延" + nextRenterCanRentAt 修复
    function adminAddStakeHours(string memory machineId, uint256 additionHours) external {
        _onlyStakeAdmin();
        require(additionHours >= 2, InvalidStakeHours());
        require(additionHours <= 4320, InvalidStakeHours());

        StakeInfo storage stakeInfo = machineId2StakeInfos[machineId];
        require(block.timestamp < stakeInfo.endAtTimestamp, MachineNotStaked(machineId));

        stakeInfo.endAtTimestamp += additionHours * 1 hours;

        // 与 addStakeHours 一致: 续期后恢复可租状态 (endRentMachine 在即将到期时设过 0)
        if (stakeInfo.nextRenterCanRentAt == 0 && !stakeInfo.isRentedByUser) {
            stakeInfo.nextRenterCanRentAt = block.timestamp;
        }

        emit AdminAddedStakeHours(msg.sender, machineId, additionHours);
        emit AfterAddHoursEndTime(machineId, stakeInfo.endAtTimestamp);
    }

    /// @notice 批量代延长 (省 gas). 已到期/未质押的机器跳过 (不 revert 整批), 防单台 race 拖垮整批
    /// @dev 实际延了哪些以 AdminAddedStakeHours/AfterAddHoursEndTime 事件为准 (链下据此回写 DB);
    ///      bounds 错误仍整批 revert (调用方编程错误).
    /// @dev ⚠️ 调用方必须对 machineIds 去重: 重复 id 会被各延一次 (endAt += N×additionHours),
    ///      绕过单次 [2,4320]h 上限. 仅 owner/stakeAdmin 可调且可逆, 故不在链上去重(string 去重 gas 贵).
    function adminAddStakeHoursBatch(string[] calldata machineIds, uint256 additionHours) external {
        _onlyStakeAdmin();
        require(additionHours >= 2, InvalidStakeHours());
        require(additionHours <= 4320, InvalidStakeHours());
        require(machineIds.length <= 100, "batch too large");

        uint256 additionSeconds = additionHours * 1 hours;
        for (uint256 i = 0; i < machineIds.length; i++) {
            StakeInfo storage stakeInfo = machineId2StakeInfos[machineIds[i]];
            // 跳过已到期/未质押 (block.timestamp >= endAtTimestamp), 不阻塞其余机器
            if (block.timestamp >= stakeInfo.endAtTimestamp) {
                continue;
            }
            stakeInfo.endAtTimestamp += additionSeconds;
            if (stakeInfo.nextRenterCanRentAt == 0 && !stakeInfo.isRentedByUser) {
                stakeInfo.nextRenterCanRentAt = block.timestamp;
            }
            emit AdminAddedStakeHours(msg.sender, machineIds[i], additionHours);
            emit AfterAddHoursEndTime(machineIds[i], stakeInfo.endAtTimestamp);
        }
    }

    // [NEW 2026-05-10] 时间感知当前挖矿阶段 — 给前端/subgraph/dune 用
    // phase storage 在 phase 7+ 自动模式下永远停在 6, 这个函数返回真实的当前 phase (1-12 或 13=ended)
    function getCurrentMiningPhase() public view returns (uint256) {
        if (rewardStartAtTimestamp == 0) {
            return 0;
        }
        uint256 phase6End = rewardStartAtTimestamp + PHASE6_BOOST_DURATION;
        if (block.timestamp < phase6End) {
            return phase;  // 仍在 boost 期, 用 storage 字段 1-6
        }
        uint256 cycleIdx = (block.timestamp - phase6End) / NORMAL_PHASE_DURATION;
        if (cycleIdx >= NUM_NORMAL_PHASES) {
            return 13;  // 24 年减半周期跑完, 挖矿停产
        }
        return 7 + cycleIdx;  // 7, 8, 9, 10, 11, 12
    }

    function oneDayAccumulatedPerShare(uint256 currentAccumulatedPerShare, uint256 totalShares)
        internal
        view
        returns (uint256)
    {
        uint256 elapsed = 1 days;
        uint256 rewardsRate = (getDailyRewardAmount()) / 1 days;

        uint256 accumulatedPerShare = currentAccumulatedPerShare + 1 ether * elapsed * rewardsRate / totalShares;

        return accumulatedPerShare;
    }

    function preCalculateRewards(uint256 calcPoint, uint256 nftCount, uint256 reserveAmount)
        public
        view
        returns (uint256)
    {
        calcPoint = calcPoint * nftCount;
        uint256 machineShares = _getMachineShares(calcPoint, reserveAmount);
        uint256 machineAccumulatedPerShare = rewardsPerCalcPoint.accumulatedPerShare;

        uint256 totalShares = totalAdjustUnit + machineShares;

        uint256 _oneDayAccumulatedPerShare = oneDayAccumulatedPerShare(machineAccumulatedPerShare, totalShares);

        uint256 rewardAmount = RewardCalculatorLib.calculatePendingUserRewards(
            machineShares, machineAccumulatedPerShare, _oneDayAccumulatedPerShare
        );

        return rewardAmount;
    }

    function setGlobalConfig(uint256 platformFeeRate_, BeneficiaryInfo[] calldata globalBeneficiaryInfos_)
        external
        onlyOwner // v19: 后端从不调用, 热钱包不该能改全平台手续费
        isValidConfigs(globalBeneficiaryInfos_)
    {
        require(platformFeeRate_ < 100, "platformFeeRate should be less than 100");
        platformFeeRate = platformFeeRate_;
        globalBeneficiaryInfos = globalBeneficiaryInfos_;
    }

    function setMachineConfig(string calldata machineId, BeneficiaryInfo[] calldata machineBeneficiaryInfos_)
        external
        onlyDLCClientWallet
        isValidConfigs(machineBeneficiaryInfos_)
    {
        machineId2BeneficiaryInfos[machineId] = machineBeneficiaryInfos_;
    }

    function clearMachineConfig(string calldata machineId) external onlyDLCClientWallet {
        delete machineId2BeneficiaryInfos[machineId];
    }

    function getMachineConfig(string memory machineId)
        public
        view
        returns (address[] memory beneficiaries, uint256[] memory rates, uint256 _platformFeeRate)
    {
        BeneficiaryInfo[] memory beneficiaryInfos;
        if (machineId2BeneficiaryInfos[machineId].length > 0) {
            beneficiaryInfos = machineId2BeneficiaryInfos[machineId];
        } else {
            beneficiaryInfos = globalBeneficiaryInfos;
        }

        if (beneficiaryInfos.length == 0) {
            return (beneficiaries, rates, 0);
        }

        beneficiaries = new address[](beneficiaryInfos.length);
        rates = new uint256[](beneficiaryInfos.length);
        for (uint8 i = 0; i < beneficiaryInfos.length; i++) {
            beneficiaries[i] = beneficiaryInfos[i].beneficiary;
            rates[i] = beneficiaryInfos[i].rate;
        }
        return (beneficiaries, rates, platformFeeRate);
    }

    function isPersonalMachine(string memory machineId) external view returns (bool) {
        return machineId2Personal[machineId];
    }

    function setMachineToPersonal(string[] calldata machineIds) external onlyOwner {
        require(machineIds.length <= 100, "batch too large");
        for (uint256 i = 0; i < machineIds.length; i++) {
            // Idempotent: only emit event when value actually changes (avoid subgraph noise)
            if (!machineId2Personal[machineIds[i]]) {
                machineId2Personal[machineIds[i]] = true;
                emit MachinePersonalChanged(machineIds[i], true);
            }
        }
    }

    /// @notice 将机器从个人版切换为网吧版（owner-only，修复误标记的机器）
    function setMachineToNonPersonal(string[] calldata machineIds) external onlyOwner {
        require(machineIds.length <= 100, "batch too large");
        for (uint256 i = 0; i < machineIds.length; i++) {
            // Idempotent: only emit event when value actually changes (avoid subgraph noise)
            if (machineId2Personal[machineIds[i]]) {
                machineId2Personal[machineIds[i]] = false;
                emit MachinePersonalChanged(machineIds[i], false);
            }
        }
    }

    function updateMachineRegisterStatus(string memory machineId,bool registered) external onlyRentAddress {
        if (registered){
            emit MachineRegistered(machineId);
        }else{
            emit MachineUnregistered(machineId);
        }
    }
}
