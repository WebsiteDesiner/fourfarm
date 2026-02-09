// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/**
 * ╔═══════════════════════════════════════════════════════════╗
 * ║            🌾 HybridFarm Reward Contract 🌾               ║
 * ║                                                           ║
 * ║  FourMeme Launch Platform Integration                     ║
 * ║  Total Supply: 1,000,000,000 (1000M)                     ║
 * ║  LP Pool:      200,000,000  (200M) → 内盘射出             ║
 * ║  Revenue:      50% Dev  /  50% Farm Rewards               ║
 * ╚═══════════════════════════════════════════════════════════╝
 *
 * 部署步骤:
 * 1. 先在 FourMeme 发射代币, 获得代币合约地址
 * 2. 部署本合约, 传入代币地址和dev钱包地址
 * 3. 管理员通过 depositReward() 存入收益
 * 4. 合约自动 50/50 分配 (Dev / 奖励池)
 * 5. 开启赛季, 玩家种菜赚农力, 赛季结束按比例领奖
 */

interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

contract HybridFarmReward {

    // ═══════════ 配置 ═══════════
    
    IERC20 public farmToken;           // 代币地址 (管理员可改)
    address public devWallet;           // Dev 钱包
    address public owner;               // 合约拥有者
    
    uint256 public constant DEV_SHARE = 50;
    uint256 public constant REWARD_SHARE = 50;
    
    // ═══════════ 状态 ═══════════
    
    uint256 public totalRewardPool;     // 奖励池余额
    uint256 public totalDistributed;    // 累计分发
    uint256 public totalDevReceived;    // Dev累计收入
    uint256 public totalDeposited;      // 累计存入
    
    // ═══════════ 赛季 ═══════════
    
    struct Season {
        uint256 rewardAmount;
        uint256 startTime;
        uint256 endTime;
        uint256 totalPower;     // 总农力
        bool active;
    }
    
    uint256 public currentSeason;
    uint256 public seasonDuration = 7 days;
    mapping(uint256 => Season) public seasons;
    
    // ═══════════ 农民 ═══════════
    
    struct Farmer {
        uint256 totalEarned;
        uint256 farmPower;      // 累计农力
        uint256 lastAction;
        bool registered;
    }
    
    mapping(address => Farmer) public farmers;
    mapping(uint256 => mapping(address => uint256)) public seasonPower;  // 赛季农力
    mapping(uint256 => mapping(address => bool)) public claimed;
    address[] public farmerList;
    
    // ═══════════ 操作冷却 ═══════════
    
    uint256 public actionCooldown = 10;  // 10秒冷却 (防刷)
    
    // ═══════════ 事件 ═══════════
    
    event Registered(address indexed farmer);
    event Deposited(uint256 total, uint256 toDev, uint256 toPool);
    event Claimed(address indexed farmer, uint256 seasonId, uint256 amount);
    event Action(address indexed farmer, string action, uint256 power);
    event StealResult(address indexed thief, address indexed victim, bool success, uint256 power);
    event SeasonStarted(uint256 id, uint256 reward);
    event SeasonEnded(uint256 id);
    event TokenUpdated(address oldToken, address newToken);
    
    // ═══════════ 修饰符 ═══════════
    
    modifier onlyOwner() { require(msg.sender == owner, "!owner"); _; }
    modifier onlyRegistered() { require(farmers[msg.sender].registered, "!registered"); _; }
    modifier cooldownCheck() {
        require(block.timestamp >= farmers[msg.sender].lastAction + actionCooldown, "cooldown");
        _;
        farmers[msg.sender].lastAction = block.timestamp;
    }
    
    // ═══════════ 构造函数 ═══════════
    
    /**
     * @param _token  FourMeme发射的代币地址
     * @param _dev    Dev收益钱包
     */
    constructor(address _token, address _dev) {
        require(_token != address(0) && _dev != address(0), "zero addr");
        farmToken = IERC20(_token);
        devWallet = _dev;
        owner = msg.sender;
    }
    
    // ═══════════════════════════════════════
    //              管理员功能
    // ═══════════════════════════════════════
    
    /**
     * @notice 管理员修改代币地址 (如果需要迁移)
     */
    function setTokenAddress(address _token) external onlyOwner {
        require(_token != address(0), "zero");
        emit TokenUpdated(address(farmToken), _token);
        farmToken = IERC20(_token);
    }
    
    /**
     * @notice 修改Dev钱包
     */
    function setDevWallet(address _dev) external onlyOwner {
        require(_dev != address(0), "zero");
        devWallet = _dev;
    }
    
    /**
     * @notice 修改操作冷却时间
     */
    function setCooldown(uint256 _cd) external onlyOwner {
        actionCooldown = _cd;
    }
    
    /**
     * @notice 修改赛季时长
     */
    function setSeasonDuration(uint256 _dur) external onlyOwner {
        seasonDuration = _dur;
    }
    
    /**
     * @notice 转移所有权
     */
    function transferOwnership(address _new) external onlyOwner {
        require(_new != address(0), "zero");
        owner = _new;
    }
    
    // ═══════════════════════════════════════
    //           存入收益 (核心)
    // ═══════════════════════════════════════
    
    /**
     * @notice 存入代币 → 自动50/50分配
     * @dev 
     *   管理员先 approve 本合约, 然后调用此函数
     *   50% 直接转给 devWallet
     *   50% 留在合约内作为奖励池
     *
     * 使用场景:
     *   FourMeme发射收益 → 管理员手动调用此函数存入
     */
    function depositReward(uint256 amount) external {
        require(amount > 0, "zero amount");
        
        // 从调用者转入
        require(farmToken.transferFrom(msg.sender, address(this), amount), "transfer in failed");
        
        // 50/50 拆分
        uint256 devAmount = (amount * DEV_SHARE) / 100;
        uint256 rewardAmount = amount - devAmount;
        
        // Dev部分直接转走
        require(farmToken.transfer(devWallet, devAmount), "dev transfer failed");
        
        // 奖励部分留在合约
        totalRewardPool += rewardAmount;
        totalDevReceived += devAmount;
        totalDeposited += amount;
        
        emit Deposited(amount, devAmount, rewardAmount);
    }
    
    // ═══════════════════════════════════════
    //              赛季管理
    // ═══════════════════════════════════════
    
    /**
     * @notice 开启新赛季
     * @param rewardForSeason 本赛季从奖励池拨出的奖励数量
     */
    function startSeason(uint256 rewardForSeason) external onlyOwner {
        require(rewardForSeason <= totalRewardPool, "insufficient pool");
        
        // 如果有进行中的赛季，先结束
        if (currentSeason > 0 && seasons[currentSeason].active) {
            _endSeason(currentSeason);
        }
        
        currentSeason++;
        seasons[currentSeason] = Season({
            rewardAmount: rewardForSeason,
            startTime: block.timestamp,
            endTime: block.timestamp + seasonDuration,
            totalPower: 0,
            active: true
        });
        
        totalRewardPool -= rewardForSeason;
        emit SeasonStarted(currentSeason, rewardForSeason);
    }
    
    /**
     * @notice 手动结束赛季
     */
    function endSeason() external onlyOwner {
        require(seasons[currentSeason].active, "not active");
        _endSeason(currentSeason);
    }
    
    function _endSeason(uint256 sid) internal {
        seasons[sid].active = false;
        seasons[sid].endTime = block.timestamp;
        emit SeasonEnded(sid);
    }
    
    // ═══════════════════════════════════════
    //          农场操作 (赚农力)
    // ═══════════════════════════════════════
    
    /**
     * @notice 注册农民 (免费)
     */
    function register() external {
        require(!farmers[msg.sender].registered, "already");
        farmers[msg.sender].registered = true;
        farmers[msg.sender].lastAction = block.timestamp;
        farmerList.push(msg.sender);
        emit Registered(msg.sender);
    }
    
    /** 种菜 +10 */
    function plant() external onlyRegistered cooldownCheck {
        _addPower(msg.sender, 10);
        emit Action(msg.sender, "plant", 10);
    }
    
    /** 浇水 +5 */
    function water() external onlyRegistered cooldownCheck {
        _addPower(msg.sender, 5);
        emit Action(msg.sender, "water", 5);
    }
    
    /** 杀虫 +5 */
    function pesticide() external onlyRegistered cooldownCheck {
        _addPower(msg.sender, 5);
        emit Action(msg.sender, "pesticide", 5);
    }
    
    /** 收菜 +20 */
    function harvest() external onlyRegistered cooldownCheck {
        _addPower(msg.sender, 20);
        emit Action(msg.sender, "harvest", 20);
    }
    
    /**
     * @notice 偷菜 - 60%成功+8, 40%失败-5
     */
    function steal(address victim) external onlyRegistered cooldownCheck {
        require(victim != msg.sender, "self");
        require(farmers[victim].registered, "!registered victim");
        
        // 伪随机 (生产环境建议接入 Chainlink VRF)
        uint256 rand = uint256(keccak256(abi.encodePacked(
            block.timestamp, block.prevrandao, msg.sender, victim
        ))) % 100;
        
        if (rand < 60) {
            _addPower(msg.sender, 8);
            emit StealResult(msg.sender, victim, true, 8);
        } else {
            uint256 curPower = seasonPower[currentSeason][msg.sender];
            uint256 penalty = curPower > 5 ? 5 : curPower;
            if (penalty > 0) {
                seasonPower[currentSeason][msg.sender] -= penalty;
                farmers[msg.sender].farmPower -= penalty;
                seasons[currentSeason].totalPower -= penalty;
            }
            emit StealResult(msg.sender, victim, false, penalty);
        }
    }
    
    function _addPower(address farmer, uint256 amount) internal {
        require(seasons[currentSeason].active, "no season");
        require(block.timestamp <= seasons[currentSeason].endTime, "season over");
        
        seasonPower[currentSeason][farmer] += amount;
        farmers[farmer].farmPower += amount;
        seasons[currentSeason].totalPower += amount;
    }
    
    // ═══════════════════════════════════════
    //              领取奖励
    // ═══════════════════════════════════════
    
    /**
     * @notice 领取指定赛季的奖励
     * @dev 奖励 = 赛季总奖励 × (你的农力 / 总农力)
     */
    function claimReward(uint256 seasonId) external onlyRegistered {
        Season storage s = seasons[seasonId];
        require(!s.active || block.timestamp >= s.endTime, "season active");
        require(!claimed[seasonId][msg.sender], "already claimed");
        require(s.totalPower > 0, "no power");
        
        uint256 myPower = seasonPower[seasonId][msg.sender];
        require(myPower > 0, "no power");
        
        // 按比例计算
        uint256 reward = (s.rewardAmount * myPower) / s.totalPower;
        require(reward > 0, "no reward");
        
        claimed[seasonId][msg.sender] = true;
        farmers[msg.sender].totalEarned += reward;
        totalDistributed += reward;
        
        require(farmToken.transfer(msg.sender, reward), "transfer failed");
        emit Claimed(msg.sender, seasonId, reward);
    }
    
    // ═══════════════════════════════════════
    //              查询函数
    // ═══════════════════════════════════════
    
    function getFarmerInfo(address f) external view returns (
        bool registered, uint256 farmPower, uint256 totalEarned, uint256 currentSeasonPower
    ) {
        Farmer storage info = farmers[f];
        return (info.registered, info.farmPower, info.totalEarned, seasonPower[currentSeason][f]);
    }
    
    function getSeasonInfo(uint256 sid) external view returns (
        uint256 reward, uint256 start, uint256 end_, uint256 totalPower, bool active
    ) {
        Season storage s = seasons[sid];
        return (s.rewardAmount, s.startTime, s.endTime, s.totalPower, s.active);
    }
    
    function pendingReward(uint256 sid, address farmer) external view returns (uint256) {
        Season storage s = seasons[sid];
        if (s.totalPower == 0) return 0;
        return (s.rewardAmount * seasonPower[sid][farmer]) / s.totalPower;
    }
    
    function farmerCount() external view returns (uint256) {
        return farmerList.length;
    }
    
    function poolBalance() external view returns (uint256) {
        return farmToken.balanceOf(address(this));
    }
    
    // ═══════════ 紧急 ═══════════
    
    function emergencyWithdraw() external onlyOwner {
        uint256 bal = farmToken.balanceOf(address(this));
        if (bal > 0) farmToken.transfer(owner, bal);
    }
    
    function emergencyWithdrawETH() external onlyOwner {
        payable(owner).transfer(address(this).balance);
    }
    
    receive() external payable {}
}
