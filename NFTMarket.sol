// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title NFTMarket
 * @notice 使用「扩展 ERC20 Token」买卖 NFT 的市场合约（事件监听版）
 *
 * 本文件在以下三个函数中加入了对应事件，供后台监听程序打印日志：
 *   1. list()          -> emit NFTListed(...)       上架事件
 *   2. buyNFT()        -> emit NFTSold(...)         普通购买成交事件
 *   3. tokensReceived()-> emit NFTSold(...)         扩展转账回调购买成交事件
 *   4. cancelListing() -> emit NFTListingCancelled(...) 下架事件（辅助）
 *
 * 配套监听脚本：同目录下的 viem_monitor.mjs（基于 viem，https://viem.sh）
 * 事件 ABI 与本合约完全一致，后台运行监听脚本即可在链上发生上架/买卖时打印日志。
 *
 * 购买方式：
 *   方式一（普通购买）：买家先 paymentToken.approve(market, price)，再调用 buyNFT(listId)
 *   方式二（回调购买）：买家调用 paymentToken.transferWithCallbackAndData(market, price, abi.encode(listId))
 *                      代币合约转账后自动回调本合约的 tokensReceived()，无需 approve Token
 *   两种方式都必须由 NFT 持有人先向市场合约授权该 NFT（approve / setApprovalForAll）。
 */

/*//////////////////////////////////////////////////////////////
                            最小接口定义
//////////////////////////////////////////////////////////////*/

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address recipient, uint256 amount) external returns (bool);
    function transferFrom(address sender, address recipient, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
}

interface IERC721 {
    function ownerOf(uint256 tokenId) external view returns (address);
    function transferFrom(address from, address to, uint256 tokenId) external;
    function safeTransferFrom(address from, address to, uint256 tokenId) external;
    function isApprovedForAll(address owner, address operator) external view returns (bool);
    function getApproved(uint256 tokenId) external view returns (address);
}

/// @notice 扩展 ERC20 接收者回调接口
interface ITokenReceiver {
    function tokensReceived(address from, uint256 amount, bytes calldata data) external returns (bool);
}

/// @notice 带回调转账能力的扩展 ERC20
interface IExtendedERC20 is IERC20 {
    function transferWithCallback(address to, uint256 value) external returns (bool);
    function transferWithCallbackAndData(address to, uint256 value, bytes calldata data) external returns (bool);
}

/*//////////////////////////////////////////////////////////////
                            NFTMarket 合约
//////////////////////////////////////////////////////////////*/

contract NFTMarket is ITokenReceiver {
    struct Listing {
        address seller;            // 上架者（出售所得 Token 的收款人）
        address nftOwner;          // 上架时 NFT 的实际持有人（支持被授权代挂单）
        address nftContractAddr;   // NFT 合约地址
        uint256 tokenId;           // NFT Token ID
        uint256 price;             // 售价（以 paymentToken 计）
        bool isActive;             // 是否仍在售
    }

    IExtendedERC20 public paymentToken;

    uint256 public nextListId;
    mapping(uint256 => Listing) public listings;

    // NFT 合约 + tokenId => listId + 1（0 表示当前未上架，防止重复挂单）
    mapping(address => mapping(uint256 => uint256)) public activeListId;

    /*//////////////////////////////////////////////////////////////
                                事 件
    //////////////////////////////////////////////////////////////*/

    /// @notice 上架事件：list() 中触发
    event NFTListed(
        uint256 indexed listId,
        address indexed seller,
        address indexed nftContractAddr,
        uint256 tokenId,
        uint256 price
    );

    /// @notice 成交事件：buyNFT() 与 tokensReceived() 中均触发，格式保持统一
    event NFTSold(
        uint256 indexed listId,
        address indexed seller,
        address indexed buyer,
        address nftContractAddr,
        uint256 tokenId,
        uint256 price
    );

    /// @notice 下架事件：cancelListing() 中触发
    event NFTListingCancelled(uint256 indexed listId);

    constructor(address _paymentTokenContractAddr) {
        require(_paymentTokenContractAddr != address(0), "NFTMarket: zero payment token");
        paymentToken = IExtendedERC20(_paymentTokenContractAddr);
    }

    /*//////////////////////////////////////////////////////////////
                                上 架
    //////////////////////////////////////////////////////////////*/

    /// @notice 上架 NFT，返回挂单 ID；调用者需为 NFT 持有人或其授权地址
    function list(address nftContractAddr, uint256 tokenId, uint256 price) external returns (uint256) {
        require(nftContractAddr != address(0), "NFTMarket: zero nft contract");
        require(price > 0, "NFTMarket: price must be greater than zero");
        require(activeListId[nftContractAddr][tokenId] == 0, "NFTMarket: already listed");

        IERC721 nftContract = IERC721(nftContractAddr);
        address nftOwner = nftContract.ownerOf(tokenId);
        require(
            msg.sender == nftOwner ||
                nftContract.isApprovedForAll(nftOwner, msg.sender) ||
                nftContract.getApproved(tokenId) == msg.sender,
            "NFTMarket: caller is not owner nor approved"
        );

        uint256 listId = nextListId++;
        listings[listId] = Listing({
            seller: msg.sender,
            nftOwner: nftOwner,
            nftContractAddr: nftContractAddr,
            tokenId: tokenId,
            price: price,
            isActive: true
        });
        activeListId[nftContractAddr][tokenId] = listId + 1;

        // 【任务 2-1】上架事件
        emit NFTListed(listId, msg.sender, nftContractAddr, tokenId, price);
        return listId;
    }

    /// @notice 取消挂单，仅原上架者可调用
    function cancelListing(uint256 listId) external {
        Listing storage listing = listings[listId];
        require(listing.isActive, "NFTMarket: listing is not active");
        require(msg.sender == listing.seller, "NFTMarket: not seller");

        listing.isActive = false;
        delete activeListId[listing.nftContractAddr][listing.tokenId];

        emit NFTListingCancelled(listId);
    }

    /*//////////////////////////////////////////////////////////////
                       购买方式一：approve + buyNFT
    //////////////////////////////////////////////////////////////*/

    /// @notice 普通购买： buyer 直接授权市场合约划转 Token 给卖家，并得到 NFT
    function buyNFT(uint256 listId) external {
        Listing storage listing = listings[listId];
        require(listing.isActive, "NFTMarket: listing is not active");
        require(msg.sender != listing.seller, "NFTMarket: seller cannot buy");
        require(
            paymentToken.balanceOf(msg.sender) >= listing.price,
            "NFTMarket: insufficient token balance"
        );

        address seller = listing.seller;
        address nftOwner = listing.nftOwner;
        address nftContractAddr = listing.nftContractAddr;
        uint256 tokenId = listing.tokenId;
        uint256 price = listing.price;

        // CEI：先改状态并发出事件，再执行外部调用，防止重入与日志乱序
        listing.isActive = false;
        delete activeListId[nftContractAddr][tokenId];
        emit NFTSold(listId, seller, msg.sender, nftContractAddr, tokenId, price);

        require(
            paymentToken.transferFrom(msg.sender, seller, price),
            "NFTMarket: token transfer failed"
        );
        IERC721(nftContractAddr).transferFrom(nftOwner, msg.sender, tokenId);
    }

    /*//////////////////////////////////////////////////////////////
                    购买方式二：transferWithCallbackAndData
    //////////////////////////////////////////////////////////////*/

    /// @notice 兼容入口：先由买家授权市场把 Token 划转到本合约，再按回调路径交割。
    ///         真正「无需 ERC20 授权」的推荐做法，是由买家直接调用
    ///         Token.transferWithCallbackAndData(market, price, abi.encode(listId))，
    ///         由 Token 回调下面的 tokensReceived；不要通过本函数间接代调，
    ///         否则 Token 看到的 msg.sender 是市场合约，会扣市场余额导致回滚。
    function buyNFTWithCallback(uint256 listId) external {
        Listing memory listing = listings[listId];
        require(listing.isActive, "NFTMarket: listing is not active");
        require(msg.sender != listing.seller, "NFTMarket: seller cannot buy");
        require(
            paymentToken.transferFrom(msg.sender, address(this), listing.price),
            "NFTMarket: token transfer failed"
        );
        _settle(listId, msg.sender, listing.price);
    }

    /// @notice 扩展 ERC20 的接收回调：由 paymentToken 在转账完成后自动调用
    /// @param from   买家（Token 转出方）
    /// @param amount 实际收到的 Token 数量
    /// @param data   abi.encode(listId)
    function tokensReceived(address from, uint256 amount, bytes calldata data) external returns (bool) {
        require(msg.sender == address(paymentToken), "NFTMarket: caller is not payment token");
        require(data.length == 32, "NFTMarket: invalid data length");
        _settle(abi.decode(data, (uint256)), from, amount);
        return true;
    }

    /// @dev 回调路径与兼容入口共用的交割逻辑：Token 此时已在市场合约账上
    function _settle(uint256 listId, address buyer, uint256 amount) internal {
        Listing storage listing = listings[listId];
        require(listing.isActive, "NFTMarket: listing is not active");
        require(amount >= listing.price, "NFTMarket: insufficient payment");
        require(buyer != listing.seller, "NFTMarket: seller cannot buy");

        address seller = listing.seller;
        address nftOwner = listing.nftOwner;
        address nftContractAddr = listing.nftContractAddr;
        uint256 tokenId = listing.tokenId;
        uint256 price = listing.price;

        // CEI：先改状态并发出事件，再执行外部调用
        listing.isActive = false;
        delete activeListId[nftContractAddr][tokenId];
        // 【任务 2-3】回调购买成交事件（与 buyNFT 使用同一事件签名）
        emit NFTSold(listId, seller, buyer, nftContractAddr, tokenId, price);

        // Token 已在调用前转入本合约：付给卖家，多付部分退还买家
        require(paymentToken.transfer(seller, price), "NFTMarket: pay seller failed");
        if (amount > price) {
            require(paymentToken.transfer(buyer, amount - price), "NFTMarket: refund failed");
        }
        IERC721(nftContractAddr).transferFrom(nftOwner, buyer, tokenId);
    }

    /// @notice 查询某个挂单的详细信息
    function getListing(uint256 listId) external view returns (Listing memory) {
        return listings[listId];
    }
}
