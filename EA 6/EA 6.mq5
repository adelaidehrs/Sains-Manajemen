#property copyright "Project 1 - Sains Manajemen"
#property version   "1.00"
#property strict
#property description "Donchian Breakout EA with midline re-arming, optional trend filter, risk-based sizing, and percentage-based trailing stop."

#include <Trade/Trade.mqh>

enum ENUM_RISK_MODE
  {
   RISK_PERCENT_EQUITY = 0,
   RISK_FIXED_MONEY    = 1
  };

input group "General Settings"
input ulong               InpMagicNumber     = 26090706;
input int                 InpDeviationPoints = 10;
input int                 InpMaxSpreadPoints = 0;
input bool                InpOnePositionOnly = true;

input group "Donchian Breakout Signal"
input ENUM_TIMEFRAMES     InpDonchianTimeframe = PERIOD_H1;
input int                 InpDonchianPeriod    = 20;

input group "Trend Filter (optional)"
input bool                InpUseTrendFilter  = false;
input int                 InpFilterMAPeriod  = 50;
input ENUM_TIMEFRAMES     InpFilterTimeframe = PERIOD_D1;
input ENUM_MA_METHOD      InpFilterMAMethod  = MODE_SMA;

input group "Risk Management"
input ENUM_RISK_MODE      InpRiskMode          = RISK_PERCENT_EQUITY;
input double               InpRiskPercent       = 1.0;
input double               InpRiskMoney         = 10.0;
input double               InpStopLossPercent   = 5.0;
input double               InpTakeProfitPercent = 1.0;

input group "Trailing Stop"
input double               InpTrailingTriggerPercent  = 0.5;
input double               InpTrailingDistancePercent = 0.1;
input double               InpTrailingStepPercent     = 0.05;

CTrade g_trade;
int    g_filterHandle = INVALID_HANDLE;

// --- Cached Donchian channel: recomputed only once per new signal-
//     timeframe bar (highest high / lowest low over the last
//     InpDonchianPeriod CLOSED bars), not on every tick. The breakout
//     check itself still happens every tick against the live bid/ask
//     so entry timing stays precise.
double   g_upperBand        = 0.0;
double   g_lowerBand        = 0.0;
bool     g_bandsValid       = false;
datetime g_lastSignalBarTime = 0;

// --- Re-arming state: after a buy (entry on a break above the upper
//     band), price must return to/below the channel midline before
//     another buy is allowed; symmetric for sells against the lower
//     band. Persisted via GlobalVariables (keyed by magic+symbol) so
//     the rule survives an MT5/terminal restart instead of resetting
//     to "armed" while price is still pinned outside the channel.
bool   g_buyArmed  = true;
bool   g_sellArmed = true;
string g_buyArmedKey  = "";
string g_sellArmedKey = "";

//+------------------------------------------------------------------+
//| Expert initialization                                            |
//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpDonchianPeriod < 2)
     {
      Print("Initialization failed: InpDonchianPeriod must be at least 2.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpStopLossPercent < 0.0)
     {
      Print("Initialization failed: InpStopLossPercent cannot be negative.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpTakeProfitPercent < 0.0)
     {
      Print("Initialization failed: InpTakeProfitPercent cannot be negative.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpTrailingTriggerPercent < 0.0 || InpTrailingDistancePercent < 0.0 || InpTrailingStepPercent < 0.0)
     {
      Print("Initialization failed: trailing stop percentages cannot be negative.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpRiskMode == RISK_PERCENT_EQUITY && InpRiskPercent <= 0.0)
     {
      Print("Initialization failed: InpRiskPercent must be greater than zero.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpRiskMode == RISK_FIXED_MONEY && InpRiskMoney <= 0.0)
     {
      Print("Initialization failed: InpRiskMoney must be greater than zero.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpUseTrendFilter && InpFilterMAPeriod < 1)
     {
      Print("Initialization failed: InpFilterMAPeriod must be at least 1.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpUseTrendFilter)
     {
      g_filterHandle = iMA(_Symbol, InpFilterTimeframe, InpFilterMAPeriod, 0, InpFilterMAMethod, PRICE_CLOSE);

      if(g_filterHandle == INVALID_HANDLE)
        {
         PrintFormat("Initialization failed: unable to create trend filter MA handle. Error=%d", GetLastError());
         return(INIT_FAILED);
        }
     }

   g_trade.SetExpertMagicNumber((long)InpMagicNumber);
   g_trade.SetDeviationInPoints(InpDeviationPoints);
   g_trade.SetTypeFillingBySymbol(_Symbol);
   g_trade.SetAsyncMode(false);

   g_buyArmedKey  = BuildArmedKey("BuyArmed");
   g_sellArmedKey = BuildArmedKey("SellArmed");

   g_buyArmed  = GlobalVariableCheck(g_buyArmedKey)  ? (GlobalVariableGet(g_buyArmedKey)  != 0.0) : true;
   g_sellArmed = GlobalVariableCheck(g_sellArmedKey) ? (GlobalVariableGet(g_sellArmedKey) != 0.0) : true;

   if(!GlobalVariableCheck(g_buyArmedKey))
      GlobalVariableSet(g_buyArmedKey, g_buyArmed ? 1.0 : 0.0);

   if(!GlobalVariableCheck(g_sellArmedKey))
      GlobalVariableSet(g_sellArmedKey, g_sellArmed ? 1.0 : 0.0);

   // Prime the channel cache immediately so the EA is fully functional
   // right after attach/restart, without waiting for a new bar to close.
   g_bandsValid = RefreshDonchianBands();
   g_lastSignalBarTime = iTime(_Symbol, InpDonchianTimeframe, 0);

   PrintFormat("Donchian Breakout EA initialized. Symbol=%s, Magic=%I64u, Donchian timeframe=%s, Period=%d, BuyArmed=%s, SellArmed=%s",
               _Symbol,
               InpMagicNumber,
               EnumToString(InpDonchianTimeframe),
               InpDonchianPeriod,
               g_buyArmed  ? "true" : "false",
               g_sellArmed ? "true" : "false");

   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| Expert deinitialization                                          |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(g_filterHandle != INVALID_HANDLE)
     {
      IndicatorRelease(g_filterHandle);
      g_filterHandle = INVALID_HANDLE;
     }
  }

//+------------------------------------------------------------------+
//| Build a persistent-state global variable key                     |
//+------------------------------------------------------------------+
string BuildArmedKey(const string suffix)
  {
   return(StringFormat("DON6_%I64u_%s_%s", InpMagicNumber, _Symbol, suffix));
  }

//+------------------------------------------------------------------+
//| Update and persist the buy-armed state, only writing on change   |
//+------------------------------------------------------------------+
void SetBuyArmed(const bool armed)
  {
   if(armed == g_buyArmed)
      return;

   g_buyArmed = armed;
   GlobalVariableSet(g_buyArmedKey, armed ? 1.0 : 0.0);
  }

//+------------------------------------------------------------------+
//| Update and persist the sell-armed state, only writing on change  |
//+------------------------------------------------------------------+
void SetSellArmed(const bool armed)
  {
   if(armed == g_sellArmed)
      return;

   g_sellArmed = armed;
   GlobalVariableSet(g_sellArmedKey, armed ? 1.0 : 0.0);
  }

//+------------------------------------------------------------------+
//| Returns true once per new bar on the Donchian timeframe          |
//+------------------------------------------------------------------+
bool IsNewSignalBar()
  {
   datetime t = iTime(_Symbol, InpDonchianTimeframe, 0);
   if(t != 0 && t != g_lastSignalBarTime)
     {
      g_lastSignalBarTime = t;
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Recompute the Donchian channel from the last InpDonchianPeriod   |
//| CLOSED bars (shift 1..Period), excluding the still-forming bar   |
//+------------------------------------------------------------------+
bool RefreshDonchianBands()
  {
   if(Bars(_Symbol, InpDonchianTimeframe) < InpDonchianPeriod + 2)
      return(false);

   int highestShift = iHighest(_Symbol, InpDonchianTimeframe, MODE_HIGH, InpDonchianPeriod, 1);
   int lowestShift   = iLowest(_Symbol, InpDonchianTimeframe, MODE_LOW, InpDonchianPeriod, 1);

   if(highestShift < 0 || lowestShift < 0)
      return(false);

   double upper = iHigh(_Symbol, InpDonchianTimeframe, highestShift);
   double lower = iLow(_Symbol, InpDonchianTimeframe, lowestShift);

   if(upper <= 0.0 || lower <= 0.0 || upper <= lower)
      return(false);

   g_upperBand = upper;
   g_lowerBand = lower;

   return(true);
  }

//+------------------------------------------------------------------+
//| Check the optional trend filter                                  |
//+------------------------------------------------------------------+
bool PassesTrendFilter(const bool isBuy, const double comparePrice)
  {
   if(!InpUseTrendFilter)
      return(true);

   if(g_filterHandle == INVALID_HANDLE)
     {
      Print("Trend filter enabled but handle is invalid. Entry skipped.");
      return(false);
     }

   if(BarsCalculated(g_filterHandle) < InpFilterMAPeriod)
      return(false);

   double buffer[];
   ArraySetAsSeries(buffer, true);

   // Last fully closed bar, for a settled comparison.
   if(CopyBuffer(g_filterHandle, 0, 1, 1, buffer) != 1)
      return(false);

   double maValue = buffer[0];

   if(isBuy)
      return(comparePrice > maValue);

   return(comparePrice < maValue);
  }

//+------------------------------------------------------------------+
//| Main tick handler                                                |
//+------------------------------------------------------------------+
void OnTick()
  {
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return;

   ManageOpenPositions(tick);

   // The channel only changes when a new bar closes - rescanning the
   // whole history every tick would be wasted work, so refresh the
   // cache only on a new bar (or if we never managed to compute one).
   if(IsNewSignalBar() || !g_bandsValid)
      g_bandsValid = RefreshDonchianBands();

   if(!g_bandsValid)
      return;

   double midline     = (g_upperBand + g_lowerBand) / 2.0;
   double marketPrice = (tick.bid + tick.ask) / 2.0;

   // Re-arming tracks the channel midline continuously, independent
   // of whether an entry is currently possible.
   if(marketPrice <= midline)
      SetBuyArmed(true);

   if(marketPrice >= midline)
      SetSellArmed(true);

   if(CanOpenNewPosition() && IsSpreadAcceptable(tick))
     {
      if(g_buyArmed && tick.ask > g_upperBand)
        {
         if(PassesTrendFilter(true, tick.ask))
           {
            if(TryOpenBuy(tick))
               SetBuyArmed(false);
           }
        }
      else if(g_sellArmed && tick.bid < g_lowerBand)
        {
         if(PassesTrendFilter(false, tick.bid))
           {
            if(TryOpenSell(tick))
               SetSellArmed(false);
           }
        }
     }
  }

//+------------------------------------------------------------------+
//| Open Buy position. Returns true only on a confirmed fill.        |
//+------------------------------------------------------------------+
bool TryOpenBuy(const MqlTick &tick)
  {
   double entryPrice = tick.ask;
   double stopLoss   = CalculateStopLoss(ORDER_TYPE_BUY, entryPrice);
   double takeProfit = CalculateTakeProfit(ORDER_TYPE_BUY, entryPrice);

   if(!AreTradeLevelsValid(ORDER_TYPE_BUY, entryPrice, stopLoss, takeProfit))
      return(false);

   double volume = CalculateRiskVolume(ORDER_TYPE_BUY, entryPrice, stopLoss);
   if(volume <= 0.0)
      return(false);

   if(!HasSufficientMargin(ORDER_TYPE_BUY, volume, entryPrice))
      return(false);

   string comment = BuildTradeComment("B");

   ResetLastError();

   bool requestSent = g_trade.Buy(volume, _Symbol, 0.0, stopLoss, takeProfit, comment);
   bool success     = requestSent && IsTradeResultSuccessful();

   if(success)
     {
      PrintFormat("BUY opened. Volume=%.2f, Estimated entry=%.5f, SL=%.5f, TP=%.5f",
                  volume, entryPrice, stopLoss, takeProfit);
     }
   else
     {
      PrintTradeFailure("BUY");
     }

   return(success);
  }

//+------------------------------------------------------------------+
//| Open Sell position. Returns true only on a confirmed fill.       |
//+------------------------------------------------------------------+
bool TryOpenSell(const MqlTick &tick)
  {
   double entryPrice = tick.bid;
   double stopLoss   = CalculateStopLoss(ORDER_TYPE_SELL, entryPrice);
   double takeProfit = CalculateTakeProfit(ORDER_TYPE_SELL, entryPrice);

   if(!AreTradeLevelsValid(ORDER_TYPE_SELL, entryPrice, stopLoss, takeProfit))
      return(false);

   double volume = CalculateRiskVolume(ORDER_TYPE_SELL, entryPrice, stopLoss);
   if(volume <= 0.0)
      return(false);

   if(!HasSufficientMargin(ORDER_TYPE_SELL, volume, entryPrice))
      return(false);

   string comment = BuildTradeComment("S");

   ResetLastError();

   bool requestSent = g_trade.Sell(volume, _Symbol, 0.0, stopLoss, takeProfit, comment);
   bool success     = requestSent && IsTradeResultSuccessful();

   if(success)
     {
      PrintFormat("SELL opened. Volume=%.2f, Estimated entry=%.5f, SL=%.5f, TP=%.5f",
                  volume, entryPrice, stopLoss, takeProfit);
     }
   else
     {
      PrintTradeFailure("SELL");
     }

   return(success);
  }

//+------------------------------------------------------------------+
//| Calculate initial stop loss (0 = no SL, per inputs)               |
//+------------------------------------------------------------------+
double CalculateStopLoss(const ENUM_ORDER_TYPE orderType, const double entryPrice)
  {
   if(InpStopLossPercent <= 0.0)
      return(0.0);

   double distance = entryPrice * InpStopLossPercent / 100.0;
   double stopLoss = (orderType == ORDER_TYPE_BUY) ? entryPrice - distance : entryPrice + distance;

   return(NormalizeDouble(stopLoss, _Digits));
  }

//+------------------------------------------------------------------+
//| Calculate initial take profit (0 = no TP, per inputs)             |
//+------------------------------------------------------------------+
double CalculateTakeProfit(const ENUM_ORDER_TYPE orderType, const double entryPrice)
  {
   if(InpTakeProfitPercent <= 0.0)
      return(0.0);

   double distance   = entryPrice * InpTakeProfitPercent / 100.0;
   double takeProfit = (orderType == ORDER_TYPE_BUY) ? entryPrice + distance : entryPrice - distance;

   return(NormalizeDouble(takeProfit, _Digits));
  }

//+------------------------------------------------------------------+
//| Validate initial trade levels                                    |
//+------------------------------------------------------------------+
bool AreTradeLevelsValid(const ENUM_ORDER_TYPE orderType,
                         const double entryPrice,
                         const double stopLoss,
                         const double takeProfit)
  {
   int    stopsLevelPoints = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   double minDistance      = stopsLevelPoints * _Point;

   if(orderType == ORDER_TYPE_BUY)
     {
      if(stopLoss > 0.0 && (stopLoss >= entryPrice || (entryPrice - stopLoss) < minDistance))
        {
         Print("BUY stop loss is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }

      if(takeProfit > 0.0 && (takeProfit <= entryPrice || (takeProfit - entryPrice) < minDistance))
        {
         Print("BUY take profit is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }
     }
   else
     {
      if(stopLoss > 0.0 && (stopLoss <= entryPrice || (stopLoss - entryPrice) < minDistance))
        {
         Print("SELL stop loss is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }

      if(takeProfit > 0.0 && (takeProfit >= entryPrice || (entryPrice - takeProfit) < minDistance))
        {
         Print("SELL take profit is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Calculate lot volume based on selected risk method.               |
//| If no stop loss is defined (InpStopLossPercent = 0) there is no   |
//| price distance to base a risk-% or fixed-money calculation on,    |
//| so volume falls back to the broker's minimum lot in that case.    |
//+------------------------------------------------------------------+
double CalculateRiskVolume(const ENUM_ORDER_TYPE orderType,
                           const double entryPrice,
                           const double stopLoss)
  {
   if(stopLoss <= 0.0)
      return(NormalizeVolumeDown(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN)));

   double riskAmount = (InpRiskMode == RISK_PERCENT_EQUITY)
                        ? AccountInfoDouble(ACCOUNT_EQUITY) * InpRiskPercent / 100.0
                        : InpRiskMoney;

   if(riskAmount <= 0.0)
      return(0.0);

   double calculatedProfit = 0.0;

   if(!OrderCalcProfit(orderType, _Symbol, 1.0, entryPrice, stopLoss, calculatedProfit))
     {
      PrintFormat("OrderCalcProfit failed. Error=%d", GetLastError());
      return(0.0);
     }

   double lossPerLot = MathAbs(calculatedProfit);

   if(lossPerLot <= 0.0)
     {
      Print("Unable to determine loss per lot.");
      return(0.0);
     }

   double rawVolume = riskAmount / lossPerLot;
   double volume    = NormalizeVolumeDown(rawVolume);

   if(volume <= 0.0)
     {
      PrintFormat("Calculated volume is below broker minimum. Raw volume=%.8f", rawVolume);
      return(0.0);
     }

   return(volume);
  }

//+------------------------------------------------------------------+
//| Normalize trade volume down to valid broker step                 |
//+------------------------------------------------------------------+
double NormalizeVolumeDown(const double volume)
  {
   double minVolume  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxVolume  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double volumeStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(minVolume <= 0.0 || maxVolume <= 0.0 || volumeStep <= 0.0)
     {
      Print("Invalid volume configuration supplied by broker.");
      return(0.0);
     }

   double cappedVolume = MathMin(volume, maxVolume);
   double stepCount    = MathFloor((cappedVolume + 1e-12) / volumeStep);
   double normalized   = stepCount * volumeStep;

   normalized = NormalizeDouble(normalized, GetVolumeDigits(volumeStep));

   if(normalized < minVolume)
      return(0.0);

   return(normalized);
  }

//+------------------------------------------------------------------+
//| Determine the number of volume decimals                          |
//+------------------------------------------------------------------+
int GetVolumeDigits(const double volumeStep)
  {
   if(volumeStep >= 1.0)
      return(0);

   int    digits = 0;
   double value  = volumeStep;

   while(value < 1.0 && digits < 8)
     {
      value *= 10.0;
      digits++;
     }

   return(digits);
  }

//+------------------------------------------------------------------+
//| Verify available free margin                                     |
//+------------------------------------------------------------------+
bool HasSufficientMargin(const ENUM_ORDER_TYPE orderType, const double volume, const double entryPrice)
  {
   double requiredMargin = 0.0;

   if(!OrderCalcMargin(orderType, _Symbol, volume, entryPrice, requiredMargin))
     {
      PrintFormat("OrderCalcMargin failed. Error=%d", GetLastError());
      return(false);
     }

   double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);

   if(requiredMargin > freeMargin)
     {
      PrintFormat("Insufficient margin. Required=%.2f, Available=%.2f", requiredMargin, freeMargin);
      return(false);
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Determine whether a new EA position may be opened                |
//+------------------------------------------------------------------+
bool CanOpenNewPosition()
  {
   bool ownPositionExists = false;
   int  totalPositions    = PositionsTotal();

   for(int index = 0; index < totalPositions; index++)
     {
      ulong ticket = PositionGetTicket(index);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;

      ulong positionMagic = (ulong)PositionGetInteger(POSITION_MAGIC);

      if(positionMagic == InpMagicNumber)
        {
         ownPositionExists = true;

         if(InpOnePositionOnly)
            return(false);
        }
      else
        {
         ENUM_ACCOUNT_MARGIN_MODE marginMode = (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE);

         if(marginMode != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
           {
            Print("New entry skipped: another strategy has an existing position on this symbol in a netting account.");
            return(false);
           }
        }
     }

   if(InpOnePositionOnly && ownPositionExists)
      return(false);

   return(true);
  }

//+------------------------------------------------------------------+
//| Check current spread                                             |
//+------------------------------------------------------------------+
bool IsSpreadAcceptable(const MqlTick &tick)
  {
   if(InpMaxSpreadPoints <= 0)
      return(true);

   double spreadPoints = (tick.ask - tick.bid) / _Point;

   if(spreadPoints > InpMaxSpreadPoints)
     {
      PrintFormat("Entry skipped: spread %.1f points exceeds configured maximum of %d points.",
                  spreadPoints, InpMaxSpreadPoints);
      return(false);
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Manage all positions owned by this EA                            |
//+------------------------------------------------------------------+
void ManageOpenPositions(const MqlTick &tick)
  {
   for(int index = PositionsTotal() - 1; index >= 0; index--)
     {
      ulong ticket = PositionGetTicket(index);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
         continue;

      ManageSinglePosition(ticket, tick);
     }
  }

//+------------------------------------------------------------------+
//| Manage trailing-stop logic for one selected position             |
//+------------------------------------------------------------------+
void ManageSinglePosition(const ulong ticket, const MqlTick &tick)
  {
   if(!PositionSelectByTicket(ticket))
      return;

   ENUM_POSITION_TYPE positionType = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
   bool                isBuy       = (positionType == POSITION_TYPE_BUY);

   double openPrice   = PositionGetDouble(POSITION_PRICE_OPEN);
   double currentSL   = PositionGetDouble(POSITION_SL);
   double currentTP   = PositionGetDouble(POSITION_TP);
   double marketPrice = isBuy ? tick.bid : tick.ask;

   if(openPrice <= 0.0 || marketPrice <= 0.0)
      return;

   double profitPercent = isBuy
                           ? ((marketPrice - openPrice) / openPrice) * 100.0
                           : ((openPrice - marketPrice) / openPrice) * 100.0;

   double candidateSL = GetClassicTrailingStop(isBuy, marketPrice, profitPercent);

   if(candidateSL <= 0.0)
      return;

   candidateSL = NormalizeDouble(candidateSL, _Digits);

   if(!CanModifyStop(isBuy, openPrice, marketPrice, currentSL, candidateSL))
      return;

   ResetLastError();

   bool requestSent = g_trade.PositionModify(ticket, candidateSL, currentTP);

   if(!requestSent || !IsTradeResultSuccessful())
     {
      PrintFormat("Position modification failed. Ticket=%I64u, Retcode=%u, Description=%s, Error=%d",
                  ticket, g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription(), GetLastError());
     }
  }

//+------------------------------------------------------------------+
//| Calculate percentage-based trailing stop                         |
//| (InpTrailingTriggerPercent = 0 disables trailing entirely)        |
//+------------------------------------------------------------------+
double GetClassicTrailingStop(const bool isBuy, const double marketPrice, const double profitPercent)
  {
   if(InpTrailingTriggerPercent <= 0.0 || InpTrailingDistancePercent <= 0.0)
      return(0.0);

   if(profitPercent < InpTrailingTriggerPercent)
      return(0.0);

   double distance = marketPrice * InpTrailingDistancePercent / 100.0;

   return(isBuy ? marketPrice - distance : marketPrice + distance);
  }

//+------------------------------------------------------------------+
//| Validate whether a stop-loss modification is permissible         |
//+------------------------------------------------------------------+
bool CanModifyStop(const bool isBuy,
                   const double openPrice,
                   const double marketPrice,
                   const double currentSL,
                   const double candidateSL)
  {
   int stopsLevelPoints  = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freezeLevelPoints = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);

   double requiredDistance     = MathMax(stopsLevelPoints, freezeLevelPoints) * _Point;
   double trailingStepDistance = openPrice * InpTrailingStepPercent / 100.0;

   if(isBuy)
     {
      if(candidateSL >= marketPrice)
         return(false);

      if((marketPrice - candidateSL) < requiredDistance)
         return(false);

      if(currentSL > 0.0)
        {
         if(candidateSL <= currentSL)
            return(false);

         if(InpTrailingStepPercent > 0.0 && (candidateSL - currentSL) < trailingStepDistance)
            return(false);
        }
     }
   else
     {
      if(candidateSL <= marketPrice)
         return(false);

      if((candidateSL - marketPrice) < requiredDistance)
         return(false);

      if(currentSL > 0.0)
        {
         if(candidateSL >= currentSL)
            return(false);

         if(InpTrailingStepPercent > 0.0 && (currentSL - candidateSL) < trailingStepDistance)
            return(false);
        }
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Build a short order comment                                      |
//+------------------------------------------------------------------+
string BuildTradeComment(const string direction)
  {
   return(StringFormat("DON6%s %d", direction, InpDonchianPeriod));
  }

//+------------------------------------------------------------------+
//| Determine whether trade server accepted the request              |
//+------------------------------------------------------------------+
bool IsTradeResultSuccessful()
  {
   uint retcode = g_trade.ResultRetcode();

   return(retcode == TRADE_RETCODE_DONE ||
          retcode == TRADE_RETCODE_DONE_PARTIAL ||
          retcode == TRADE_RETCODE_PLACED);
  }

//+------------------------------------------------------------------+
//| Print a standardized trade failure message                       |
//+------------------------------------------------------------------+
void PrintTradeFailure(const string action)
  {
   PrintFormat("%s request failed. Retcode=%u, Description=%s, Error=%d",
               action, g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription(), GetLastError());
  }
//+------------------------------------------------------------------+