// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC1155/extensions/ERC1155Supply.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Strings.sol";

contract PortfolioPropertyToken is ERC1155Supply, Ownable {
    struct Property {
        address propertyOwner;     // Owner who tokenizes the property
        string propertyAddress;    // e.g., "123 Main St"
        uint256 propertyValue;     // Full property value in wei
        uint256 tokenizedValue;    // Tokenized portion in wei (e.g., 40% of propertyValue)
        uint256 tokenizedPercentage; // Basis points (e.g., 4000 = 40%)
        uint256 tokenPrice;        // Price per token in wei
        uint256 totalSupply;       // Total tokens for tokenized portion
        string uri;                // Metadata URI
        bool isActive;             // For soft deletion
        uint256 version;           // For updates
    }

    mapping(uint256 => Property) public properties;
    mapping(address => uint256) public listingFeeDeposits; // Tracks fees deposited by property owners
    uint256 public nextPropertyId;
    uint256 public platformFeeBasisPoints = 100; // 1% (adjustable)
    uint256 public listingFee = 0.1 ether; // Fixed fee for onboarding
    uint256 public constant MAX_HOLDERS = 100; // Limit to prevent gas issues
    
    event PropertyCreated(uint256 indexed id, address propertyOwner, string propertyAddress, uint256 tokenizedValue, uint256 totalSupply, uint256 tokenPrice, string uri);
    event TokensBought(uint256 indexed id, address buyer, uint256 amount, uint256 fee);
    event TokensSoldP2P(uint256 indexed id, address seller, address buyer, uint256 amount, uint256 price, uint256 fee);
    event DividendsDistributed(uint256 indexed id, uint256 totalAmount, uint256 fee);
    event PropertyDeactivated(uint256 indexed id);
    event PropertyUpdated(uint256 indexed oldId, uint256 indexed newId, string reason);
    event PropertyExited(uint256 indexed id, uint256 proceeds, uint256 fee);
    event ListingFeeDeposited(address indexed propertyOwner, uint256 amount);

    constructor(string memory baseURI) ERC1155(baseURI) Ownable(msg.sender) {}

    // Property owner deposits listing fee
    function depositListingFee() external payable {
        require(msg.value >= listingFee, "Insufficient deposit");
        listingFeeDeposits[msg.sender] += msg.value;
        emit ListingFeeDeposited(msg.sender, msg.value);
    }

    // Create a new property (platform owner calls, uses property owner's deposited fee)
    function createProperty(
        address _propertyOwner,
        string memory _propertyAddress,
        uint256 _propertyValue,
        uint256 _tokenizedPercentage, // Basis points (10000 = 100%)
        uint256 _tokenPrice,
        uint256 _totalSupply,
        string memory _uri
    ) external onlyOwner {
        require(_tokenizedPercentage <= 10000, "Percentage exceeds 100%");
        require(listingFeeDeposits[_propertyOwner] >= listingFee, "Insufficient fee deposited");
        
        listingFeeDeposits[_propertyOwner] -= listingFee; // Deduct fee
        uint256 tokenizedValue = (_propertyValue * _tokenizedPercentage) / 10000;

        uint256 id = nextPropertyId++;
        properties[id] = Property({
            propertyOwner: _propertyOwner,
            propertyAddress: _propertyAddress,
            propertyValue: _propertyValue,
            tokenizedValue: tokenizedValue,
            tokenizedPercentage: _tokenizedPercentage,
            tokenPrice: _tokenPrice,
            totalSupply: _totalSupply,
            uri: _uri,
            isActive: true,
            version: 1
        });

        _mint(_propertyOwner, id, _totalSupply, ""); // Mint to property owner

        payable(owner()).transfer(listingFee); // Fee to platform

        emit PropertyCreated(id, _propertyOwner, _propertyAddress, tokenizedValue, _totalSupply, _tokenPrice, _uri);
    }

    // Internal buy logic (primary sale from property owner)
    function _buySingle(uint256 _id, uint256 _amount, uint256 _value) internal {
        Property storage prop = properties[_id];
        require(prop.isActive, "Property inactive");
        require(_value == _amount * prop.tokenPrice, "Incorrect value");
        require(balanceOf(prop.propertyOwner, _id) >= _amount, "Insufficient supply");

        uint256 fee = (_value * platformFeeBasisPoints) / 10000;
        uint256 net = _value - fee;

        payable(owner()).transfer(fee); // Platform fee
        payable(prop.propertyOwner).transfer(net); // Net to property owner

        _safeTransferFrom(prop.propertyOwner, msg.sender, _id, _amount, "");

        emit TokensBought(_id, msg.sender, _amount, fee);
    }

    // Buy single token (primary sale)
    function buyTokens(uint256 _id, uint256 _amount) external payable {
        _buySingle(_id, _amount, msg.value);
    }

    // Batch buy (primary sale)
    function buyTokensBatch(uint256[] memory _ids, uint256[] memory _amounts) external payable {
        require(_ids.length == _amounts.length, "Arrays mismatch");

        uint256 totalValue = 0;
        for (uint256 i = 0; i < _ids.length; i++) {
            totalValue += _amounts[i] * properties[_ids[i]].tokenPrice;
        }
        require(msg.value == totalValue, "Incorrect ETH amount");

        for (uint256 i = 0; i < _ids.length; i++) {
            uint256 singleValue = _amounts[i] * properties[_ids[i]].tokenPrice;
            _buySingle(_ids[i], _amounts[i], singleValue);
        }
    }

    // P2P secondary trade (buyer calls, seller must approve contract)
    function buyFromSeller(address _seller, uint256 _id, uint256 _amount, uint256 _price) external payable {
        require(msg.value == _price, "Incorrect payment");
        require(isApprovedForAll(_seller, address(this)), "Seller must approve contract");

        Property storage prop = properties[_id];
        require(prop.isActive, "Property inactive");
        require(balanceOf(_seller, _id) >= _amount, "Seller insufficient balance");

        uint256 fee = (_price * platformFeeBasisPoints) / 10000;
        uint256 net = _price - fee;

        payable(owner()).transfer(fee); // Platform fee
        payable(_seller).transfer(net); // Net to seller

        _safeTransferFrom(_seller, msg.sender, _id, _amount, "");

        emit TokensSoldP2P(_id, _seller, msg.sender, _amount, _price, fee);
    }

    // Distribute dividends (rental income for tokenized portion)
    function distributeDividends(uint256 _id, address[] memory _holders) external payable {
        Property storage prop = properties[_id];
        require(msg.sender == prop.propertyOwner, "Only property owner");
        require(msg.value > 0, "No dividends");
        require(prop.isActive, "Property inactive");

        uint256 fee = (msg.value * platformFeeBasisPoints) / 10000;
        uint256 net = msg.value - fee;

        payable(owner()).transfer(fee); // Platform fee

        uint256 totalDistributed = 0;
        for (uint256 i = 0; i < _holders.length; i++) {
            uint256 holderBalance = balanceOf(_holders[i], _id);
            if (holderBalance > 0) {
                uint256 share = (holderBalance * net) / prop.totalSupply;
                payable(_holders[i]).transfer(share);
                totalDistributed += share;
            }
        }
        require(totalDistributed == net, "Distribution mismatch");

        emit DividendsDistributed(_id, net, fee);
    }

    // Modified: Require msg.value to cover proceeds
    function sellProperty(uint256 _id, uint256 _tokenizedProceeds, address[] memory _holders) external payable {
        Property storage prop = properties[_id];
        require(msg.sender == prop.propertyOwner, "Only property owner");
        require(prop.isActive, "Already exited");
        require(_holders.length <= MAX_HOLDERS, "Too many holders");
        require(msg.value == _tokenizedProceeds, "Incorrect proceeds amount");

        uint256 fee = (_tokenizedProceeds * platformFeeBasisPoints) / 10000;
        uint256 net = _tokenizedProceeds - fee;

        payable(owner()).transfer(fee);

        uint256 totalDistributed = 0;
        for (uint256 i = 0; i < _holders.length; i++) {
            address holder = _holders[i];
            require(holder != address(0), "Invalid holder address");
            uint256 holderBalance = balanceOf(holder, _id);
            if (holderBalance > 0) {
                uint256 share = (holderBalance * net) / prop.totalSupply;
                payable(holder).transfer(share);
                totalDistributed += share;
                _burn(holder, _id, holderBalance);
            }
        }
        require(totalDistributed == net, "Distribution mismatch");

        prop.isActive = false;

        emit PropertyExited(_id, net, fee);
    }

    // Soft deactivate
    function deactivateProperty(uint256 _id) external onlyOwner {
        Property storage prop = properties[_id];
        require(prop.isActive, "Already deactivated");
        prop.isActive = false;
        emit PropertyDeactivated(_id);
    }

    // Versioned update (creates new ID)
    function updateProperty(
        uint256 _oldId,
        string memory _newPropertyAddress,
        uint256 _newPropertyValue,
        uint256 _newTokenizedPercentage,
        uint256 _newTokenPrice,
        uint256 _newTotalSupply,
        string memory _newUri,
        string memory _reason
    ) external onlyOwner {
        Property storage oldProp = properties[_oldId];
        require(oldProp.isActive, "Inactive");

        oldProp.isActive = false;

        uint256 newId = nextPropertyId++;
        uint256 newTokenizedValue = (_newPropertyValue * _newTokenizedPercentage) / 10000;
        properties[newId] = Property({
            propertyOwner: oldProp.propertyOwner,
            propertyAddress: _newPropertyAddress,
            propertyValue: _newPropertyValue,
            tokenizedValue: newTokenizedValue,
            tokenizedPercentage: _newTokenizedPercentage,
            tokenPrice: _newTokenPrice,
            totalSupply: _newTotalSupply,
            uri: _newUri,
            isActive: true,
            version: oldProp.version + 1
        });

        _mint(oldProp.propertyOwner, newId, _newTotalSupply, "");

        emit PropertyUpdated(_oldId, newId, _reason);
    }

    // Withdraw accumulated fees
    function withdraw() external onlyOwner {
        payable(owner()).transfer(address(this).balance);
    }

    // Set platform fee
    function setPlatformFee(uint256 _basisPoints) external onlyOwner {
        platformFeeBasisPoints = _basisPoints;
    }

    // Set listing fee
    function setListingFee(uint256 _fee) external onlyOwner {
        listingFee = _fee;
    }

    // URI override
    function uri(uint256 _id) public view override returns (string memory) {
        return string(abi.encodePacked(super.uri(_id), Strings.toString(_id), ".json"));
    }
}
